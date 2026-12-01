"""Entirely synthetic identities/qualified review observations for unit tests."""
import uuid
from controller.server.service import utc


def context(printer_id, now, prepared_artifact=None):
    generation = str(uuid.uuid5(uuid.NAMESPACE_URL, "synthetic-print-review/" + printer_id))
    return {"schema_version": 1, "artifact": prepared_artifact,
            "adapter": {"id": "synthetic-connect", "version": "unit-test", "session_generation": generation},
            "target": {"printer_id": printer_id, "serial": "SYNTHETIC-SERIAL-" + printer_id, "model": "Synthetic H2C",
                       "firmware": "synthetic", "selection_generation": generation, "hardware_generation": generation},
            "mapping": [{"filament_index": 0, "project_filament_group": 1, "ams_id": "SYNTHETIC-AMS-A", "slot_id": "A1",
                         "material_type": "PLA", "slot_generation": generation, "nozzle_side": "right",
                         "hotend_identifier": "R", "rack_id": None, "nozzle_diameter_um": 400,
                         "nozzle_type": "Standard", "nozzle_generation": generation}],
            "options": {"plate_surface": "synthetic-plate", "bed_leveling": "auto", "flow_calibration": "off",
                        "nozzle_offset_calibration": "on", "timelapse": False, "use_ams": True},
            "observation": {"id": str(uuid.uuid4()), "observed_at": utc(now), "source_reported_at": None,
                            "source": "synthetic-qualified-ui", "qualified": True, "freshness_method": "qualified_live_ui",
                            "receipt_id": str(uuid.uuid4())}, "blockers": []}
