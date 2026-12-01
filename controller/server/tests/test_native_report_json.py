"""Real decoder→sink seam, synthetic bytes/receipt only; no helper or network."""
import json,struct,threading,time,unittest,uuid
from types import SimpleNamespace
from controller.server.native_server import NativeReportSink
from controller.server.report_stream import ReportFrameDecoder,ReportStreamError
from controller.server.task_observation import TaskStreamReceipt

BAD={
 'duplicate_print':b'{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING"},"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}',
 'duplicate_state':b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"RUNNING","gcode_state":"IDLE"}}',
 'duplicate_unrelated':b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","extra":{"x":1,"x":2}}}',
 'nan_constant':b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","extra":NaN}}',
 'positive_infinity_constant':b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","extra":Infinity}}',
 'negative_infinity_constant':b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","extra":-Infinity}}',
 'overflow_number':b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","extra":1e999}}',
}
VALID=b'{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}'
METRICS={}
class Camera:
 def __init__(self):self.received=[];self.closed=0
 def begin(self,*unused):pass
 def receive(self,*args):self.received.append(args)
 def disconnect(self,*unused):self.closed+=1
class NativeReportJSONTests(unittest.TestCase):
 def setUp(self):
  self.now=time.time();self.mono=time.monotonic();self.session=str(uuid.uuid4());self.identity='f'*64
  self.service=SimpleNamespace(lock=threading.RLock(),worker=None,clock=time.monotonic)
  self.camera=Camera();self.sink=None
  def factory(session,identity):
   self.sink=NativeReportSink(self.service,'synthetic',session,identity,self.camera);return self.sink
  self.decoder=ReportFrameDecoder(self.identity,factory,wall=lambda:self.now,monotonic=lambda:self.mono,host_uptime=lambda:self.mono)
  self.frame('subscribed',0,b'')
 def tearDown(self):self.decoder.close()
 def frame(self,kind,sequence,payload):
  metadata=json.dumps(dict(schema_version=1,kind=kind,session_id=self.session,serial_sha256=self.identity,sequence=sequence,received_at=self.now,received_monotonic=self.mono)).encode()
  body=struct.pack('>I',len(metadata))+metadata+payload
  self.decoder.feed(struct.pack('>I',len(body))+body)
 def invalid(self,name,payload):
  error=None
  try:self.frame('report',1,payload)
  except ReportStreamError as exc:error=exc.code
  METRICS[name]={'published':self.service.worker is not None,'full':self.sink.has_current_full,'camera_calls':len(self.camera.received),'model_evidence':self.sink.model_evidence is not None,'rejected':error is not None}
  self.assertEqual(error,'report_stream_consumer_failed')
  self.assertIsNone(self.service.worker);self.assertFalse(self.sink.has_current_full)
  self.assertIsNone(self.sink.model_evidence);self.assertEqual(self.sink.last_sequence,-1)
  self.assertEqual(self.camera.received,[]);self.assertTrue(self.sink.closed);self.assertEqual(self.camera.closed,1)
 def test_valid_full_positive(self):
  self.frame('report',1,VALID)
  METRICS['valid_full']={'published':self.service.worker is not None,'full':self.sink.has_current_full}
  self.assertEqual(self.service.worker['printer']['state'],'idle');self.assertTrue(self.sink.has_current_full)
  self.assertEqual(self.service.worker['printer']['observed_at'],self.sink.model_evidence['observed_at'])
  self.assertEqual(self.camera.received[0][2].received_at,self.now)
 def test_broken_json(self):self.invalid('broken_json',b'{"print":')
 def test_invalid_after_valid_does_not_advance_receipt_or_publish_to_camera(self):
  self.frame('report',1,VALID);before=self.sink.last_sequence
  with self.assertRaisesRegex(ReportStreamError,'^report_stream_consumer_failed$'):self.frame('report',2,BAD['duplicate_state'])
  self.assertEqual(self.sink.last_sequence,before);self.assertEqual(len(self.camera.received),1)
  self.assertTrue(self.sink.closed);self.assertIsNone(self.service.worker)
 def test_valid_info_delta_camera_and_unrelated_shapes_keep_existing_semantics(self):
  self.frame('report',1,b'{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab H2C"}]}}')
  self.assertIsNone(self.service.worker);self.assertFalse(self.sink.has_current_full);self.assertIsNotNone(self.sink.model_evidence)
  self.frame('report',2,b'{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE"}}')
  self.assertIsNone(self.service.worker)
  self.frame('report',3,VALID);printer=self.service.worker['printer'];observed=self.sink.model_evidence['observed_at']
  self.frame('report',4,b'{"print":{"ipcam":{"available":true},"extra":1.25}}')
  self.assertIs(self.service.worker['printer'],printer);self.assertEqual(self.sink.model_evidence['observed_at'],observed)
  self.frame('report',5,b'{"extension":{"flag":true}}');self.assertIs(self.service.worker['printer'],printer)
 def test_stale_identity_and_retired_generation_guard_remain_before_parse(self):
  receipt=TaskStreamReceipt(self.session,self.identity,1,self.now-16,self.mono-16)
  with self.assertRaisesRegex(Exception,'^native_report_identity_changed$'):self.sink.receive(BAD['duplicate_state'],receipt)
  self.assertEqual(self.sink.last_sequence,-1);self.assertEqual(self.camera.received,[])
  newer=NativeReportSink(self.service,'synthetic',str(uuid.uuid4()),self.identity)
  with self.assertRaisesRegex(Exception,'^native_report_identity_changed$'):
   self.sink.receive(VALID,TaskStreamReceipt(self.session,self.identity,1,time.time(),time.monotonic()))
  self.sink.disconnect();self.assertIs(self.service._native_model_sink,newer);newer.disconnect()
for name,payload in BAD.items():
 def case(self,name=name,payload=payload):self.invalid(name,payload)
 setattr(NativeReportJSONTests,'test_'+name,case)

ROOTS={'root_array':b'[]','root_null':b'null','root_string':b'"status"','root_number':b'12','root_bool':b'true'}
def nonobject(self,name,payload):
 self.frame('report',1,VALID)
 prior_sequence=self.sink.last_sequence;prior_model=self.sink.model_evidence;prior_worker=self.service.worker
 prior_full=self.sink.has_current_full;prior_camera=len(self.camera.received);error=None
 receipt=TaskStreamReceipt(self.session,self.identity,2,self.now,self.mono)
 try:self.sink.receive(payload,receipt)
 except ValueError as exc:error=type(exc).__name__
 METRICS[name]={'direct_rejected':error is not None,'sequence_advanced':self.sink.last_sequence!=prior_sequence,'model_changed':self.sink.model_evidence is not prior_model,'camera_changed':len(self.camera.received)!=prior_camera,'worker_changed':self.service.worker is not prior_worker,'full_changed':self.sink.has_current_full!=prior_full}
 self.assertEqual(error,'ValueError');self.assertEqual(self.sink.last_sequence,prior_sequence)
 self.assertIs(self.sink.model_evidence,prior_model);self.assertIs(self.service.worker,prior_worker)
 self.assertEqual(self.sink.has_current_full,prior_full);self.assertEqual(len(self.camera.received),prior_camera)
 with self.assertRaisesRegex(ReportStreamError,'^report_stream_consumer_failed$'):self.frame('report',2,payload)
 self.assertTrue(self.sink.closed);self.assertIsNone(self.service.worker)
 newer=NativeReportSink(self.service,'synthetic',str(uuid.uuid4()),self.identity)
 newer.receive(VALID,TaskStreamReceipt(newer.session,self.identity,1,time.time(),time.monotonic()))
 replacement=self.service.worker
 with self.assertRaisesRegex(Exception,'^native_report_identity_changed$'):self.sink.receive(payload,receipt)
 self.sink.disconnect();self.assertIs(self.service._native_model_sink,newer);self.assertIs(self.service.worker,replacement)
 newer.disconnect()
for name,payload in ROOTS.items():
 def case(self,name=name,payload=payload):nonobject(self,name,payload)
 setattr(NativeReportJSONTests,'test_'+name,case)
