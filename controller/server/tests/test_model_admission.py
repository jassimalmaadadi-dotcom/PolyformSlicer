"""Offline model-admission tests: fake authenticated status and no worker."""
import threading
import unittest
import uuid
from types import SimpleNamespace
from controller.server.service import ControllerService, utc

class ModelAdmissionTests(unittest.TestCase):
    def setUp(self):
        self.now = 1800000000.0
        self.serial = 'a' * 64
        self.session = str(uuid.uuid4())
        self.sub = {'session_id': self.session, 'printer_serial_sha256': self.serial, 'unqualified_observed': False}
        self.ev = {'session_id': self.session, 'printer_serial_sha256': self.serial, 'printer_type': None, 'product_name': None}
        self.sink = SimpleNamespace(model_status=lambda: (self.sub, self.ev))
        self.service = ControllerService.__new__(ControllerService)
        self.service.lock = threading.RLock(); self.service.clock = lambda: 100.0; self.service.wall = lambda: self.now
        self.service.motion_controls = None; self.service._native_model_sink = self.sink
        self.service.model_restrictions = SimpleNamespace(restricted=lambda _: False)
        self.service.worker = {'seen': 100.0, 'printer': {'observed_at': utc(self.now), 'identity': {'schema_version': 1, 'serial_sha256': self.serial, 'source': 'lan_authenticated_mqtt'}}}
        self.sink.printer = self.service.worker['printer']; self.sink.has_current_full = True

    def test_all_legacy_models_and_ota_names_with_current_session(self):
        for code in ['BL-P001', 'BL-P002', 'C11', 'C12', 'C13', 'N1', 'N2S', 'N6', 'N6-V2', 'N7', 'N7-V2', 'N9', 'O1C', 'O1C2', 'O1C2-V2', 'O1D', 'O1D-V2', 'O1E', 'O1E-V2', 'O1S', 'O1S-V2']:
            self.ev['printer_type'] = code; self.ev['product_name'] = None
            self.assertIsNone(self.service.model_write_block(self.serial), code)
        for product in ['Bambu Lab A1', 'Bambu Lab A1 mini', 'Bambu Lab A2L', 'Bambu Lab H2C', 'Bambu Lab H2D', 'Bambu Lab H2D Pro', 'Bambu Lab H2S', 'Bambu Lab P1P', 'Bambu Lab P1S', 'Bambu Lab P2S', 'Bambu Lab X1', 'Bambu Lab X1 Carbon', 'Bambu Lab X1E', 'Bambu Lab X2D']:
            self.ev['printer_type'] = None; self.ev['product_name'] = product
            self.assertIsNone(self.service.model_write_block(self.serial), product)

    def test_unknown_h3c_stale_mismatch_and_restriction_never_admit(self):
        self.ev['printer_type'] = 'N10'; self.assertIsNotNone(self.service.model_write_block(self.serial))
        self.ev['printer_type'] = 'FUTURE'; self.ev['product_name'] = 'Bambu Lab H2C'
        self.assertIsNotNone(self.service.model_write_block(self.serial))
        self.ev['printer_type'] = 'O1C2'; self.sub['unqualified_observed'] = True
        self.assertIsNotNone(self.service.model_write_block(self.serial))
        self.sub['unqualified_observed'] = False; self.ev['session_id'] = str(uuid.uuid4())
        self.assertIsNotNone(self.service.model_write_block(self.serial))
        self.ev['session_id'] = self.session
        self.assertIsNotNone(self.service.model_write_block('b' * 64))
        self.service.worker['seen'] = 0.0
        self.assertIsNotNone(self.service.model_write_block(self.serial))
