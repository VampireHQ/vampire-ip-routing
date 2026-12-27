"""Integration tests using a local dashboard with isolated state and real HTTP sessions."""
import concurrent.futures
import json
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

from dashboard import vampire_dashboard as d, vampire_node_agent as agent


class ResellerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.patch = patch.multiple(d,VAMPIRE_DIR=folder.name,STATE_FILE=str(self.root/'state.json'),
                                    INTERNAL_KEY_FILE=str(self.root/'internal.key'),SESSIONS={})
        self.patch.start()
        self.addCleanup(self.patch.stop)
        self.server=d.ThreadedHTTPServer(('127.0.0.1',0),d.DashboardHandler)
        self.addCleanup(self.server.server_close)
        threading.Thread(target=self.server.serve_forever,kwargs={'poll_interval':.02},daemon=True).start()
        self.addCleanup(self.server.shutdown)
        self.url='http://127.0.0.1:'+str(self.server.server_port)+'/api/'
        st=d.default_state()
        st['gateway']['dashboard_port']=self.server.server_port
        d.set_mode(st,'reseller')
        d.op_assign_node_ports(st,'primary','1000-3000')
        d.save_state(st)
        self.admin=self.call('keys',{'name':'Billing'},internal=True)
        self.key=self.admin['api_key']
        self.a=self.call('resellers',{'name':'Provider A','assigned_ports':'40000–40019,40030-40039'},self.key)
        self.rid=self.a['reseller']['id']
        self.ak=self.a['api_key']
        self.b=self.call('resellers',{'name':'Provider B','assigned_ports':'50000-50100'},self.key)
        self.bk=self.b['api_key']

    def call(self,path,data=None,key=None,status=200,internal=False,cookie=None,login=False):
        headers={'Content-Type':'application/json'}
        if internal:
            headers['X-Vampire-Internal']=d.ensure_internal_key()
        if key:
            headers['Authorization']='Bearer '+key
        if cookie:
            headers['Cookie']=cookie
        req=urllib.request.Request(self.url+path,headers=headers,data=json.dumps(data).encode() if data is not None else None)
        try:
            resp=urllib.request.urlopen(req,timeout=6)
        except urllib.error.HTTPError as err:
            resp=err
        with resp:
            reply=json.load(resp)
            self.assertEqual(resp.code,status,(path,reply.get('error')))
            if login:
                return resp.headers['Set-Cookie'].split(';')[0]
            return reply

    def test_lifecycle(self):
        created=self.call('nodes',{'name':'Server 1','port_count':10},self.ak)
        n=created['node']
        self.assertEqual(n['assigned_ports'],'40000-40009')
        self.assertEqual(n['reseller_id'],self.rid)
        self.assertIn(n['token'],created['install_command'])
        nid=n['id']
        self.call('nodes/assign',dict(node_id=nid,assigned_ports='40002-40012'),self.ak)
        self.call('nodes/auto',dict(node_id=nid,auto_forward=False),self.ak)
        rule=self.call('rules',dict(node_id=nid,ports='40003',proto='tcp',local_port=80),self.ak)['rule']
        self.call('rules/toggle',dict(id=rule['id']),self.ak)
        self.call('rules/delete',dict(id=rule['id']),self.ak)
        self.call('resellers/delete',dict(reseller_id=self.rid),self.key,400)
        self.call('resellers/assign',dict(reseller_id=self.rid,assigned_ports='40010-40039'),self.key,400)
        self.call('resellers/assign',dict(reseller_id=self.rid,assigned_ports='40000-40049'),self.key)
        self.call('nodes/delete',dict(node_id=nid),self.ak)
        self.call('node/sync',dict(token=n['token']),status=403)
        self.call('resellers/delete',dict(reseller_id=self.rid),self.key)
        self.call('overview',key=self.ak,status=401)
        self.call('nodes',{'assigned_ports':'40000-40049'},self.key)

    def test_isolation(self):
        a=self.call('nodes',dict(port_count=3),self.ak)['node']
        b=self.call('nodes',dict(port_count=2),self.bk)['node']
        rule=self.call('rules',dict(node_id=b['id'],ports='50000'),self.bk)['rule']
        for endpoint in ['nodes/assign','nodes/delete','nodes/auto','rules','ssh','ports/check','test-pages/add','test-pages/remove']:
            self.call(endpoint,dict(node_id=b['id'],assigned_ports='40007',ports='50001'),self.ak,403)
        for endpoint in ['rules/delete','rules/toggle']:
            self.call(endpoint,dict(id=rule['id'],node_id=a['id']),self.ak,403)
        for endpoint in ['keys','keys/delete','gateway/mode','gateway/credentials','resellers','resellers/delete']:
            self.call(endpoint,dict(node_id=a['id'],id=self.admin['key']['id']),self.ak,403)
        self.call('nodes',dict(port_count=3,reseller_id=self.b['reseller']['id']),self.ak,403)
        with patch.object(d,'GLOBAL_TRAFFIC',dict(d.GLOBAL_TRAFFIC,history=[{'in_bps':123456}],total_in=123456)):
            view=self.call('overview',key=self.ak)
            self.assertEqual(view['traffic']['history'],[])
            self.assertEqual(view['traffic']['total_in'],0)
        self.assertEqual(set(view['nodes']),{a['id']})
        self.assertEqual(set(view['resellers']),{self.rid})
        self.assertNotIn(b['token'],json.dumps(view))
        self.assertEqual(view['rules'],[])
        self.assertEqual(view['api_keys'],[])
        self.call('resellers',key=self.ak,status=403)
        self.call('keys',key=self.ak,status=403)
        self.assertEqual(self.call('rules',key=self.bk)['rules'][0]['id'],rule['id'])

    def test_limits_and_concurrent_allocations(self):
        for spec in ['40010-40031','50001','40020','2244']:
            self.call('nodes',dict(assigned_ports=spec),self.ak,400)
        for spec in ['40004','50010','2001']:
            self.call('resellers',dict(name='Overlap',assigned_ports=spec),self.key,400)
        self.call('nodes',dict(assigned_ports='40010'),self.key,400)
        self.call('nodes/assign',dict(node_id='primary',assigned_ports='40002'),self.key,400)
        self.call('gateway/mode',dict(mode='shared'),internal=True,status=400)
        self.call('nodes',dict(port_count=21),self.ak,400)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            spans=list(pool.map(lambda _: self.call('nodes',dict(port_count=5),self.ak)['node']['assigned_ports'], range(6)))
        self.assertEqual(len(set(spans)),6)
        self.call('nodes',dict(port_count=1),self.ak,400)

    def test_rotate_revoke_and_cookie(self):
        def login(key):
            return self.call('login',dict(mode='node',token=key),login=True)
        cookie=login(self.ak)
        self.assertEqual(self.call('overview',cookie=cookie)['role'],'reseller')
        self.assertNotIn(self.ak,Path(d.STATE_FILE).read_text())
        self.assertNotIn('digest',json.dumps(self.call('overview',key=self.key)))
        rotated=self.call('resellers/rotate',dict(reseller_id=self.rid),self.key)['api_key']
        self.call('overview',key=self.ak,status=401)
        self.call('overview',cookie=cookie,status=401)
        self.call('overview',key=rotated)
        self.call('keys',dict(name='forbidden'),self.key,403)
        self.call('keys/delete',dict(id=self.admin['key']['id']),internal=True)
        self.call('overview',key=self.key,status=401)
        self.call('overview',key=rotated)

    def test_node_and_frp(self):
        node=self.call('nodes',dict(name='X',reseller_id=self.rid,port_count=2),self.key)['node']
        cookie=self.call('login',dict(mode='node',token=node['token']),login=True)
        self.call('nodes',dict(port_count=1),cookie=cookie,status=403)
        self.call('overview',key=node['token'],status=401)
        user=dict(user=node['id'],metas=dict(node_token=node['token']))
        for p in (40000,40001,40002,50000):
            content=dict(user=user,remote_port=p,proxy_type='tcp',proxy_name=node['id']+'.port-test')
            result=self.call('frp/plugin?op=NewProxy',dict(content=content))
            self.assertEqual(result['reject'],p>40001)
        self.call('nodes/delete',dict(node_id=node['id']),self.ak)
        self.call('overview',cookie=cookie,status=401)
        config=self.root/'frpc.toml'
        config.write_text('serverPort = 20000\n[[proxies]]\nremotePort = 40000\n')
        env=dict(GATEWAY_IP='127.0.0.1',DASHBOARD_PORT=self.server.server_port,TOKEN=node['token'])
        with patch.object(agent,'load_env',return_value=env),patch.object(agent,'scan_listening_ports',return_value=[]), \
             patch.object(agent,'FRPC_TOML',str(config)),patch.object(agent.subprocess,'run') as run:
            with self.assertRaises(urllib.error.HTTPError):
                agent.sync_once(start_listeners=True)
            self.assertNotIn('[[proxies]]',config.read_text())
            run.assert_called_once()


if __name__ == '__main__':
    unittest.main()
