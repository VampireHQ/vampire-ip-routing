from pathlib import Path
import socket
import urllib.request
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch

from dashboard import vampire_dashboard as d, vampire_node_agent as agent


class RoutingTests(unittest.TestCase):
    def setUp(self):
        self.state = d.default_state()
        self.node = self.state['nodes']['primary']
        self.assign('8907-9987')

    def assign(self, spec):
        return d.op_assign_node_ports(self.state, 'primary', spec)

    def proxies(self):
        return d.build_desired_proxies_for_node(self.state, self.node)

    def test_pasted_split(self):
        d.set_mode(self.state,'shared')
        self.assertEqual(self.assign('0–32767'),'1-32767')
        second = d.op_create_node(self.state,'Second','32768–65535')
        self.assertEqual(second['assigned_ports'],'32768-65535')
        for sep in '‐‑‒–—―−﹘﹣－':
            self.assertEqual(d.parse_port_ranges(f'8907 {sep} 9987')[0],[(8907,9987)])
        with self.assertRaises(ValueError):
            self.assign('0–32768')

    def test_ranges(self):
        self.assertEqual(self.assign('8907-9400, 9401-9987'), '8907-9987')
        self.assertEqual(d.count_ports_in_ranges(d.parse_port_ranges('8907-9987')[0]), 1081)
        for spec in ['9987-8907', '0', '65536', '80,,90', *map(str, agent.SKIP_PORTS)]:
            with self.assertRaises(ValueError):
                self.assign(spec)
        self.assertEqual(self.assign('0-65535'), '0-65535')
        self.assertEqual(self.assign('0-100'), '1-100')

    def test_gap_and_reserved(self):
        self.assign('8907-9100,9500-9987')
        with self.assertRaises(ValueError):
            d.op_add_rule(self.state, 'primary', '', 'tcp', '8907-9987')
        self.assign('7499,7501')
        d.op_add_rule(self.state, 'primary', '', 'tcp', '7499-7501')
        self.assertEqual([p['remotePort'] for p in self.proxies()], [7499,7501])

    def test_mode_switch(self):
        d.set_mode(self.state, 'shared')
        self.assertEqual(self.node['assigned_ports'], '8907-9987')
        with self.assertRaises(ValueError):
            d.op_create_node(self.state, 'Second', '9987-9990')
        d.op_create_node(self.state, 'Second', '9988-9990')
        with self.assertRaises(ValueError):
            d.set_mode(self.state, 'dedicated')
        with self.assertRaises(ValueError):
            self.assign('8907-9988')

    def test_listeners(self):
        self.node['auto_forward'] = False
        d.op_add_rule(self.state, 'primary', '', 'both', '8907-9987')
        self.node['listening_ports'] = [{'port':p,'proto':pr} for p in [8906,8907,9987,9988] for pr in ['tcp','udp']]
        self.assertEqual([p['remotePort'] for p in self.proxies()], [8907,8907,9987,9987])
        self.assign('9987')
        self.assertEqual([p['remotePort'] for p in self.proxies()], [9987,9987])

    def test_ssh(self):
        d.op_add_rule(self.state, 'primary', '', 'both', '8907-8910')
        d.op_ssh(self.state,'primary',8907,22)
        d.op_ssh(self.state,'primary',8907,2222)
        self.assertEqual(len([r for r in self.state['rules'] if r.get('service') == 'ssh']),1)
        self.assertEqual(self.proxies()[0]['localPort'],2222)
        self.assertEqual(self.proxies()[1]['localPort'],8907)
        for p in (8906,9988,7500,0,False,None):
            with self.assertRaises(ValueError):
                d.op_ssh(self.state,'primary',p,22)
        self.assertEqual(self.proxies()[0]['localPort'],2222)

    def test_create_ports(self):
        d.op_add_rule(self.state,'primary','Web','tcp','8907',local_port=80)
        d.op_add_rule(self.state,'primary','Games','udp','8908-8910,8912')
        self.assertEqual([p['remotePort'] for p in self.proxies()], [8907,8908,8909,8910,8912])
        self.assertEqual(self.proxies()[0]['localPort'],80)
        with self.assertRaises(ValueError):
            d.op_add_rule(self.state,'primary','Duplicate','tcp','8907',local_port=80)

    def test_mapped_check(self):
        d.op_add_rule(self.state,'primary','Range','both','8907-8910')
        d.op_ssh(self.state,'primary',8907,22)
        with patch.object(d, 'probe_single_port', side_effect=lambda *args: args[-1]):
            self.assertEqual(d.check_ports_live(self.state,'primary','8907'),[22])
            with self.assertRaises(ValueError):
                d.check_ports_live(self.state,'primary','8906')

    def test_auto_ssh(self):
        with tempfile.TemporaryDirectory() as folder, patch.multiple(d, VAMPIRE_DIR=folder,
                STATE_FILE=folder+'/state.json', INTERNAL_KEY_FILE=folder+'/internal.key'), \
                patch.object(agent,'NODE_ENV_FILE',folder+'/node.env'), \
                d.ThreadedHTTPServer(('127.0.0.1',0), d.DashboardHandler) as server, socket.socket() as busy:
            d.set_mode(self.state,'shared')
            self.assign('32768-65535')
            self.state['gateway']['dashboard_port'] = server.server_port
            self.node['name'] = 'SkyEshan 2'
            self.node['test_pages'] = [32769]
            self.node['listening_ports'] = [{'port':32770, 'proto':'tcp'}]
            d.op_add_rule(self.state,'primary','App','tcp','32771-32773')
            busy.bind(('0.0.0.0',32768))
            busy.listen()
            d.save_state(self.state)
            threading.Thread(target=server.serve_forever,daemon=True).start()
            try:
                token = self.node['token']
                Path(agent.NODE_ENV_FILE).write_text(f"GATEWAY_IP=127.0.0.1\nTOKEN={token}\nDASHBOARD_PORT={server.server_port}\n")
                with patch.object(agent,'offer_root_password') as prompt:
                    with patch.object(agent,'local_ssh_endpoint',side_effect=ValueError('No SSH host key')):
                        with self.assertRaisesRegex(ValueError,'No SSH host key'):
                            agent.setup_ssh([])
                    self.assertFalse(any(r.get('service')=='ssh' for r in d.load_state()['rules']))
                    with patch.object(agent,'ssh_host_keys',side_effect=[{'node'},{'other'}]), \
                            patch.object(agent,'time') as clock:
                        clock.monotonic.side_effect = [0,31]
                        with self.assertRaisesRegex(ValueError,'Root password unchanged'):
                            agent.setup_ssh([])
                    prompt.assert_not_called()
                    with patch.object(agent,'ssh_host_keys',return_value={'node'}):
                        agent.setup_ssh([])
                    prompt.assert_called_once()
                    rules = [r for r in d.load_state()['rules'] if r.get('service')=='ssh']
                    self.assertEqual([(r['ports'],r['local_port']) for r in rules],[('32774',22)])
            finally:
                server.shutdown()

    def test_ipv6_ssh(self):
        with patch.object(agent, 'ssh_host_keys', side_effect=[set(),{'host'}]), \
                patch.object(agent.socket,'create_connection',side_effect=ConnectionRefusedError):
            self.assertEqual(agent.local_ssh_endpoint(22),('::1',{'host'}))
        d.op_ssh(self.state,'primary',8907,22,'::1')
        self.assertEqual(self.proxies()[0]['localIP'],'::1')
        d.op_ssh(self.state,'primary',8907,22)
        self.assertEqual(self.proxies()[0]['localIP'],'::1')
        with self.assertRaises(ValueError):
            d.op_ssh(self.state,'primary',8907,22,'192.0.2.5')

    def test_local_public_key_fallback(self):
        with patch.object(agent,'ssh_host_keys',return_value=set()), \
                patch.object(agent.socket,'create_connection') as connect, \
                patch.object(agent.Path,'glob') as files:
            stream = connect.return_value.__enter__.return_value.makefile.return_value.__enter__.return_value
            stream.readline.return_value = b'SSH-2.0-OpenSSH_test'
            public_file = Mock()
            public_file.read_bytes.return_value = b'ssh-ed25519 test-public-key node'
            files.return_value = [public_file]
            self.assertEqual(agent.local_ssh_endpoint(22), ('127.0.0.1',{('ssh-ed25519','test-public-key')}))
            stream.readline.return_value = b'HTTP/1.1 200'
            with self.assertRaises(ValueError):
                agent.local_ssh_endpoint(22)

    def test_local_errors(self):
        with patch.object(agent.subprocess,'run') as scan, \
                patch.object(agent.socket,'create_connection',side_effect=ConnectionRefusedError('refused')):
            scan.return_value.stdout = ''
            scan.return_value.stderr = 'key exchange failed'
            with self.assertRaises(ValueError) as ctx:
                agent.local_ssh_endpoint(22)
            for msg in ('127.0.0.1','::1','refused','key exchange failed'):
                self.assertIn(msg,str(ctx.exception))

    def test_root_prompt(self):
        with patch.object(agent.sys.stdin,'isatty',return_value=True), \
                patch.object(agent.subprocess,'run') as command:
            command.return_value.returncode = 0
            with patch('builtins.input',return_value=''):
                agent.offer_root_password()
            command.assert_not_called()
            with patch('builtins.input',return_value='yes'):
                agent.offer_root_password()
            command.assert_called_once_with(['passwd','root'])

    def test_existing_ssh22_target(self):
        proxies = [
            dict(remotePort=22,localPort=22,type="tcp",localIP="127.0.0.1"),
            dict(remotePort=22,localPort=22,type="udp",localIP="127.0.0.1"),
            dict(remotePort=8907,localPort=22,type="tcp",localIP="127.0.0.1"),
            dict(remotePort=24,localPort=24,type="tcp",localIP="127.0.0.1"),
        ]
        def config(enabled):
            return agent.build_frpc_toml("localhost",{"proxies":proxies},"test","test",enabled)
        self.assertNotIn('localIP = "::1"',config(False))
        fixed = config(True)
        self.assertEqual(fixed.count('localIP = "::1"'),1)
        self.assertIn('name = "port-22-tcp"\ntype = "tcp"\nlocalIP = "::1"',fixed)
        proxies[0]["localIP"] = "192.0.2.9"
        self.assertEqual(config(True),config(False))

    def test_ssh22_verification(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(agent,'VAMPIRE_DIR',folder), \
                patch.object(agent,'load_env',return_value=dict(GATEWAY_IP='127.0.0.1',TOKEN='test')), \
                patch.object(agent,'host_public_keys',return_value={'node'}), \
                patch.object(agent,'ssh_host_keys',side_effect=[{'wrong'},{'node'},{'node'}]):
            marker = Path(folder)/'ssh22-ipv6'
            with self.assertRaises(ValueError):
                agent.configure_ssh22('ipv6')
            self.assertFalse(marker.exists())
            agent.configure_ssh22('ipv6')
            self.assertTrue(marker.exists())
            agent.configure_ssh22('default')
            self.assertFalse(marker.exists())

    def test_legacy_page_migration(self):
        self.assertEqual(self.state['rules'], [])
        self.assertEqual(self.node['test_pages'], [])
        self.assign('8080')
        custom, _ = d.op_add_rule(self.state,'primary','My app','tcp','8080')
        self.state['rules'].append(dict(custom,id='rule-success-8080'))
        with tempfile.TemporaryDirectory() as folder, patch.multiple(d,VAMPIRE_DIR=folder,
                STATE_FILE=folder+'/state.json'):
            d.save_state(self.state)
            self.assertEqual(d.load_state()['rules'], [custom])
        installer = Path('vampire.sh').read_text(encoding='utf8')
        self.assertNotIn('start_test_page_silent',installer)
        self.assertNotIn('enable --now vampire-web',installer)
        self.assertIn('disable --now vampire-web.service',installer)
        self.assertNotIn('http.server 8080" 2>',installer)

    def test_invalid_page_requests(self):
        for args in ([],['all'],['0'],['65536'],['7500'],['8000-8500'],['disable','8080']):
            with self.assertRaises(ValueError):
                agent.manage_test_pages(args)
        self.node['listening_ports'] = [{'proto':'tcp','port':8907}]
        d.op_add_rule(self.state,'primary','app','tcp','8909',local_port=80)
        for p in ('8906','8907','8909'):
            with self.assertRaises(ValueError):
                d.op_add_test_pages(self.state,'primary',p)
        self.assertEqual(self.node['test_pages'],[])

    def test_disable_old_gateway(self):
        with patch.object(agent,'load_env',return_value={'GATEWAY_IP':'localhost','TOKEN':'test'}), \
                patch.object(agent.urllib.request,'urlopen') as call, patch.object(agent.json,'load') as load:
            load.side_effect = [{'ok':True}, {'rules':[
                {'id':'custom','ports':'8080','node_id':'primary'},
                {'id':'rule-success-8080','ports':'8080','node_id':'primary'}]}, {'ok':True}]
            agent.manage_test_pages(['disable'])
            self.assertEqual(call.call_count,3)
            req=call.call_args[0][0]
            self.assertTrue(req.full_url.endswith('/api/rules/delete'))
            self.assertEqual(agent.json.loads(req.data),{'id':'rule-success-8080'})

    def test_page_lifecycle(self):
        with tempfile.TemporaryDirectory() as folder, patch.multiple(d, VAMPIRE_DIR=folder,
                STATE_FILE=folder+'/state.json', INTERNAL_KEY_FILE=folder+'/internal.key'), \
                patch.multiple(agent,NODE_ENV_FILE=folder+'/node.env',VAMPIRE_DIR=folder,
                               FRPC_TOML=folder+'/frpc.toml'), \
                patch.object(agent,'scan_listening_ports',return_value=[]), \
                d.ThreadedHTTPServer(('127.0.0.1',0),d.DashboardHandler) as server:
            with socket.socket() as tmp:
                tmp.bind(('127.0.0.1',0))
                port = tmp.getsockname()[1]
            d.set_mode(self.state,'shared')
            self.assign(str(port))
            other = d.op_create_node(self.state,'Other','8907')
            d.op_add_test_pages(self.state,other['id'],'8907')
            d.save_state(self.state)
            Path(agent.NODE_ENV_FILE).write_text(f"GATEWAY_IP=127.0.0.1\nTOKEN={self.node['token']}\nDASHBOARD_PORT={server.server_port}\n")
            threading.Thread(target=server.serve_forever,daemon=True).start()
            try:
                def sync():
                    return agent.sync_once(apply_reload=False,start_listeners=True)['proxies']
                self.assertEqual(sync(),[])
                agent.manage_test_pages([str(port)])
                self.assertEqual(len(sync()),2)
                agent.manage_test_pages([str(port)])
                self.assertEqual(len(sync()),2)
                with urllib.request.urlopen(f'http://127.0.0.1:{port}/',timeout=3) as reply:
                    self.assertIn(f'Port {port} Works!'.encode(),reply.read())
                    self.assertEqual(reply.headers['Cache-Control'],'no-store')
                with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as udp:
                    udp.settimeout(3)
                    udp.sendto(b'ping',('127.0.0.1',port))
                    self.assertEqual(udp.recv(128),f'VAMPIRE_PONG:{port}'.encode())
                agent.manage_test_pages(['disable'])
                agent.manage_test_pages(['disable'])
                self.assertEqual(sync(),[])
                self.assertNotIn(port,agent.ACTIVE_TEST_PAGES)
                with socket.socket() as tcp, socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as udp:
                    tcp.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
                    tcp.bind(('127.0.0.1',port))
                    udp.bind(('127.0.0.1',port))
                self.assertEqual(d.load_state()['nodes'][other['id']]['test_pages'],[8907])
            finally:
                agent.sync_test_pages([], 'localhost', 'fixture')
                server.shutdown()

    def test_installer(self):
        installer = Path('vampire.sh').read_text(encoding='utf8')
        for key,mod in [('DASH',d),('AGENT',agent)]:
            tag = 'VAMPIRE_' + key + '_PY_EOF'
            self.assertEqual(installer.split("<< '"+tag+"'\n")[1].split('\n'+tag)[0],
                             Path(mod.__file__).read_text(encoding='utf8').rstrip())

    def test_node_to_gateway(self):
        with tempfile.TemporaryDirectory() as folder, patch.multiple(d, VAMPIRE_DIR=folder,
                STATE_FILE=folder+'/state.json', INTERNAL_KEY_FILE=folder+'/internal.key'), \
                patch.object(agent,'NODE_ENV_FILE',folder+'/node.env'), \
                d.ThreadedHTTPServer(('127.0.0.1',0), d.DashboardHandler) as server, socket.socket() as ssh:
            self.state['gateway']['dashboard_port'] = server.server_port
            d.save_state(self.state)
            threading.Thread(target=server.serve_forever,daemon=True).start()
            try:
                token = self.node['token']
                Path(agent.NODE_ENV_FILE).write_text(f"GATEWAY_IP=127.0.0.1\nTOKEN={token}\nDASHBOARD_PORT={server.server_port}\n")
                self.assertEqual(d.run_cli(['assign-ports','primary','8907-9987']),0)
                self.assertEqual(d.run_cli(['set-mode','shared']),0)
                ssh.bind(('127.0.0.1',0))
                ssh.listen()
                local = ssh.getsockname()[1]
                with patch.object(agent, 'ssh_host_keys', return_value={'test-key'}):
                    agent.setup_ssh(['8907',str(local)])
                data=d.internal_api_call('POST','/api/node/sync',{'token':token,'listening':[]})
                self.assertEqual(data['proxies'][0]['localPort'],local)
                self.assertIn('remotePort = 8907',agent.build_frpc_toml('127.0.0.1',data,token,'test'))
                for port in (8906,8907,9987,9988):
                    content={'remote_port':port,'user':{'metas':{'node_token':token}}}
                    res=d.internal_api_call('POST','/api/frp/plugin?op=NewProxy',{'content':content})
                    self.assertEqual(res['reject'],not 8907 <= port <= 9987)
            finally:
                server.shutdown()


if __name__ == '__main__':
    unittest.main()
