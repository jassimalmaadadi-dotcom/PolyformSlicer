"""Exercise the real HTTP dispatcher in memory: no socket/server/helper."""
import email.message
import hashlib
import io
import json
import types
import unittest
from controller.server.http_server import ControllerHandler
from controller.server.tests import test_artifact_transfers as fixture
from controller.server.artifact_transfers import CHUNK_BYTES


class MemoryRoutes(unittest.TestCase):
    setUp = fixture.ArtifactTransferTests.setUp
    def call(self, method, path, data=b'', headers=(), authorized=True):
        h=ControllerHandler.__new__(ControllerHandler)
        h.command=method;h.path=path;h.rfile=io.BytesIO(data);h.wfile=io.BytesIO();h.close_connection=False
        h.server=types.SimpleNamespace(service=self.service,token='synthetic-token')
        h.headers=email.message.Message()
        if authorized:h.headers['Authorization']='Bearer synthetic-token'
        for key,value in headers:h.headers[key]=value
        h.code=None;h.response_headers={}
        h.send_response=lambda code:setattr(h,'code',code)
        h.send_header=lambda key,value:h.response_headers.__setitem__(key,value)
        h.end_headers=lambda:None
        h.dispatch()
        return h.code,h.response_headers,h.wfile.getvalue()
    def begin(self, authorized=True, extra=()):
        body=json.dumps(self.manifest).encode()
        return self.call('POST','/v1/artifact-transfers/'+self.id,body,
            [('Content-Type','application/json'),('Content-Length',str(len(body))),*extra],authorized)
    def put(self, offset, data=None, extra=()):
        data=self.data[offset:offset+CHUNK_BYTES] if data is None else data
        return self.call('PUT','/v1/artifact-transfers/'+self.id+'/chunks/'+str(offset),data,
            [('Content-Type','application/octet-stream'),('Content-Length',str(len(data))),
             ('X-Chunk-SHA256',hashlib.sha256(data).hexdigest()),*extra])
    def test_authentication_duplicate_headers_and_chunk_cap_precede_writes(self):
        self.assertEqual(self.begin(authorized=False)[0],401)
        self.assertEqual(self.transfers.db.execute('SELECT COUNT(*) FROM artifact_transfers').fetchone()[0],0)
        self.assertEqual(self.begin(extra=[('Authorization','Bearer synthetic-token')])[0],401)
        self.assertEqual(self.begin()[0],200)
        self.assertEqual(self.put(0,extra=[('X-Chunk-SHA256','a'*64)])[0],400)
        self.assertEqual(self.put(0,b'x'*(CHUNK_BYTES+1))[0],413)
        self.assertEqual(self.transfers.get(self.id)['committed_bytes'],0)
    def test_complete_requires_empty_body_and_no_print_route_is_invoked(self):
        self.assertEqual(self.begin()[0],200)
        self.assertEqual(self.put(0)[0],200);self.assertEqual(self.put(0)[0],200)
        self.assertEqual(self.put(CHUNK_BYTES)[0],200)
        path='/v1/artifact-transfers/'+self.id+'/complete'
        self.assertEqual(self.call('POST',path,b'x',[('Content-Length','1')])[0],413)
        code,_,raw=self.call('POST',path)
        self.assertEqual(code,200);self.assertEqual(json.loads(raw)['state'],'completed')
        self.assertEqual(self.call('POST',path)[2],raw)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM jobs').fetchone()[0],0)
    def test_ranges_are_exact_authenticated_bounded_and_streams_always_close(self):
        opened=[];payload=b'abcdef';sha=hashlib.sha256(payload).hexdigest()
        def content(identifier):
            self.assertEqual(identifier,self.id);stream=io.BytesIO(payload);opened.append(stream)
            return stream,{'size':len(payload),'sha256':sha}
        self.service.printer_storage=types.SimpleNamespace(content=content)
        self.addCleanup(lambda:setattr(self.service,'printer_storage',None))
        path='/v1/printer-storage/operations/'+self.id+'/content'
        self.assertEqual(self.call('GET',path,authorized=False)[0],401);self.assertEqual(opened,[])
        code,headers,raw=self.call('GET',path,headers=[('Range','bytes=2-4')])
        self.assertEqual((code,raw),(206,b'cde'));self.assertEqual(headers['Content-Range'],'bytes 2-4/6')
        self.assertEqual(headers['X-Artifact-SHA256'],sha);self.assertEqual(headers['X-Storage-Operation-ID'],self.id)
        for ranges in [[('Range','bytes=0-')],[('Range','bytes=0-6')],[('Range','bytes=0-1'),('Range','bytes=2-3')],
                       [('Range','bytes=0-1,2-3')],[('Range','bytes=-1-2')]]:
            self.assertEqual(self.call('GET',path,headers=ranges)[0],416)
        self.assertTrue(all(s.closed for s in opened))
    def test_cancel_tombstone_is_final_and_does_not_publish(self):
        self.begin();self.put(0)
        path='/v1/artifact-transfers/'+self.id
        self.assertEqual(json.loads(self.call('POST',path+'/cancel')[2])['state'],'cancelled')
        self.assertEqual(json.loads(self.call('GET',path)[2])['state'],'cancelled')
        self.assertNotEqual(self.put(CHUNK_BYTES)[0],200)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM artifacts').fetchone()[0],0)

class NegotiatedLimits(unittest.TestCase):
    def test_print_limit_requires_new_helper_and_keeps_existing_archive_boundary(self):
        from controller.server import lan_print as lp
        from controller.server.tests import test_lan_print as fixtures
        with __import__('tempfile').TemporaryDirectory() as temporary:
            from pathlib import Path
            root=Path(temporary);root.chmod(0o700);link=fixtures.FakeLink()
            jobs=lp.LanPrintJobs(root/'jobs.sqlite3',link,enabled=True,artifact_lookup=lambda _:None,
                                 controller_id=fixtures.CONTROLLER,session_id=fixtures.SESSION)
            try:
                self.assertEqual(jobs.maximum_package_bytes(),30*1024*1024)
                link.snapshot=lambda:{'version':lp.LARGE_TRANSFER_HELPER_VERSION}
                self.assertEqual(jobs.maximum_package_bytes(),512*1024*1024)
                self.assertEqual(jobs.status()['max_package_bytes'],512*1024*1024)
                self.assertEqual(lp.MAX_ARTIFACT_BYTES,512*1024*1024)
                jobs.max_package_bytes=1024
                self.assertEqual(jobs.maximum_package_bytes(),1024)
                self.assertEqual(link.sent,[])
            finally:jobs.close()
