import XCTest
@testable import Studio

/// Device > Status panel controls: the exact fields Bambu Studio sends,
/// H2C limits, enable rules, confirmations and report decoding.
/// No printer, no network.
final class StudioPrintControlsTests: XCTestCase {
    /// A merged H2C (O1C2) push_status with the new protocol (cfg/fun/aux/stat).
    private func snapshot(_ fields: String, model: String = "O1C2", newProtocol: Bool = true) throws -> StudioPrinterSnapshot {
        let flags = newProtocol && !fields.contains("\"cfg\"") ? #""cfg":"0","fun":"0","aux":"0","stat":"0","# : ""
        let json = #"{"print":{"command":"push_status","msg":0,"printer_type":""# + model + #"","# + flags + fields + "}}"
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }

    private func report(_ fields: String, model: String = "O1C2", newProtocol: Bool = true) throws -> StudioPrintControlReport {
        StudioPrintControlReport(try snapshot(fields, model: model, newProtocol: newProtocol))
    }

    /// Two extruders (right 180 °C, left 26 °C), both hotends mounted, right active.
    private let dual = #""device":{"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":180},{"id":1,"info":8,"temp":26}]}},"bed_temper":24,"bed_target_temper":0,"chamber_temper":26"#

    private func idle(_ extra: String = "") throws -> StudioPrintControlReport {
        try report(#""gcode_state":"IDLE","# + extra + dual)
    }

    private func state(_ value: String, _ extra: String = "") throws -> StudioPrintControlReport {
        try report(#""gcode_state":""# + value + #"","# + extra + dual)
    }

    private func only(_ messages: [StudioPrintControlMessage], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        XCTAssertEqual(messages.count, 1, file: file, line: line)
        XCTAssertEqual(messages.first?.envelope, "print", file: file, line: line)
        return try XCTUnwrap(messages.first?.fields, file: file, line: line)
    }

    // MARK: Routes

    func testRoutesListEveryCommandThePanelSends() throws {
        XCTAssertEqual(StudioPrintControlCommand.routes, [
            "print.pause", "print.resume", "print.stop", "print.print_speed", "print.set_nozzle_temp", "print.set_bed_temp",
            "print.set_ctt", "system.ledctrl", "print.set_fan", "print.set_airduct", "print.xyz_ctrl", "print.back_to_center",
            "print.set_extrusion_length", "print.gcode_line", "print.skip_objects",
        ])
        XCTAssertTrue(StudioPrintControlCommand.routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        let airDuct = #""device":{"type":1,"airduct":{"modeCur":0,"subMode":0,"modeList":[{"modeId":0,"ctrl":[16],"off":[]},{"modeId":1,"ctrl":[16],"off":[]}],"parts":[{"id":16,"func":1,"state":0,"range":6553600}]},"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":180},{"id":1,"info":8,"temp":26}]}}"#
        let capable = try report(#""gcode_state":"PAUSE","cfg":"0","fun":"40c100000000","aux":"0","stat":"0","# + airDuct)
        let fallback = try report(#""gcode_state":"PAUSE","# + dual, newProtocol: false)
        let actions: [StudioPrintControlAction] = [
            .pause, .resume, .stop, .speed(.sport), .nozzleTemperature(extruderID: 1, celsius: 220), .bedTemperature(60),
            .chamberTemperature(45), .chamberLight(on: true), .chamberLight(on: false), .fan(partID: 1, step: 6),
            .airDuctMode(1), .coolingFilter(on: true), .jog(.x, millimetres: 10), .jog(.z, millimetres: -1), .home,
            .extrude(extruderID: 0, millimetres: 10),
        ]
        for report in [capable, fallback] {
            for action in actions {
                for message in StudioPrintControlCommand.messages(for: action, report) {
                    XCTAssertTrue(StudioPrintControlCommand.routes.contains(message.route), "\(action) → \(message.route)")
                }
            }
        }
    }

    // MARK: Command fields

    func testJobAndSpeedCommandsMatchBambuStudio() throws {
        for (fields, name) in [(StudioPrintControlCommand.pause(), "pause"), (StudioPrintControlCommand.resume(), "resume"),
                               (StudioPrintControlCommand.stop(), "stop")] {
            XCTAssertEqual(Set(fields.keys), ["command", "param"])
            XCTAssertEqual(fields["command"] as? String, name)
            XCTAssertEqual(fields["param"] as? String, "", "Bambu always sends an empty param")
        }
        let speed = StudioPrintControlCommand.printSpeed(.sport)
        XCTAssertEqual(Set(speed.keys), ["command", "param"])
        XCTAssertEqual(speed["command"] as? String, "print_speed")
        XCTAssertEqual(speed["param"] as? String, "3", "The level is a string")
        XCTAssertEqual(StudioPrintControlSpeed.allCases.map { StudioPrintControlCommand.printSpeed($0)["param"] as? String },
                       ["1", "2", "3", "4"])
        XCTAssertEqual(StudioPrintControlSpeed.allCases.map(\.title), ["Silent", "Standard", "Sport", "Ludicrous"])
        let running = try state("RUNNING")
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .stop, running))["command"] as? String, "stop")
    }

    func testTemperatureCommandsMatchBambuStudio() throws {
        let nozzle = StudioPrintControlCommand.nozzleTemperature(extruderIndex: 1, celsius: 220)
        XCTAssertEqual(Set(nozzle.keys), ["command", "extruder_index", "target_temp"])
        XCTAssertEqual(nozzle["command"] as? String, "set_nozzle_temp")
        XCTAssertEqual(nozzle["extruder_index"] as? Int, 1)
        XCTAssertEqual(nozzle["target_temp"] as? Int, 220)
        let bed = StudioPrintControlCommand.bedTemperature(60)
        XCTAssertEqual(Set(bed.keys), ["command", "temp"])
        XCTAssertEqual(bed["command"] as? String, "set_bed_temp"); XCTAssertEqual(bed["temp"] as? Int, 60)
        let chamber = StudioPrintControlCommand.chamberTemperature(45)
        XCTAssertEqual(Set(chamber.keys), ["command", "ctt_val"])
        XCTAssertEqual(chamber["command"] as? String, "set_ctt"); XCTAssertEqual(chamber["ctt_val"] as? Int, 45)
        XCTAssertEqual(StudioPrintControlCommand.bedGcode(60), "M140 S60\n")
        XCTAssertEqual(StudioPrintControlCommand.nozzleGcode(220), "M104 S220\n")
        let gcode = StudioPrintControlCommand.gcode("M140 S60\n")
        XCTAssertEqual(Set(gcode.keys), ["command", "param"])
        XCTAssertEqual(gcode["command"] as? String, "gcode_line")

        // Dual extruders use set_nozzle_temp with the physical extruder (0 right, 1 left).
        let dual = try idle()
        let left = try only(StudioPrintControlCommand.messages(for: .nozzleTemperature(extruderID: 1, celsius: 230), dual))
        XCTAssertEqual(left["command"] as? String, "set_nozzle_temp"); XCTAssertEqual(left["extruder_index"] as? Int, 1)
        // A single extruder uses M104 (TEMP_OF_NORMAL_TYPE).
        let single = try report(#""gcode_state":"IDLE","device":{"extruder":{"state":1,"info":[{"id":0,"info":8,"temp":30}]}}"#, model: "N7")
        XCTAssertEqual(single.extruderCount, 1)
        let m104 = try only(StudioPrintControlCommand.messages(for: .nozzleTemperature(extruderID: 0, celsius: 200), single))
        XCTAssertEqual(m104["command"] as? String, "gcode_line"); XCTAssertEqual(m104["param"] as? String, "M104 S200\n")
        // The bed uses set_bed_temp only with fun bit 39 on the new protocol, else M140.
        let m140 = try only(StudioPrintControlCommand.messages(for: .bedTemperature(60), dual))
        XCTAssertEqual(m140["param"] as? String, "M140 S60\n")
        let mqtt = try report(#""gcode_state":"IDLE","cfg":"0","fun":"8000000000","aux":"0","stat":"0","# + self.dual)
        XCTAssertTrue(mqtt.mqttBedTemperature)
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .bedTemperature(60), mqtt))["command"] as? String, "set_bed_temp")
        let oldProtocol = try report(#""gcode_state":"IDLE","fun":"8000000000","# + self.dual, newProtocol: false)
        XCTAssertFalse(oldProtocol.mqttBedTemperature, "Bit 39 is read in parse_new_info only")
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .chamberTemperature(45), dual))["command"] as? String, "set_ctt")
    }

    func testChamberLightSendsBothNodes() throws {
        let messages = StudioPrintControlCommand.messages(for: .chamberLight(on: false), try idle())
        XCTAssertEqual(messages.map(\.envelope), ["system", "system"])
        XCTAssertEqual(messages.map { $0.fields["led_node"] as? String }, ["chamber_light", "chamber_light2"])
        for message in messages {
            XCTAssertEqual(Set(message.fields.keys), ["command", "led_node", "led_mode", "led_on_time", "led_off_time",
                                                      "loop_times", "interval_time"])
            XCTAssertEqual(message.fields["command"] as? String, "ledctrl")
            XCTAssertEqual(message.fields["led_mode"] as? String, "off")
            XCTAssertEqual(message.fields["led_on_time"] as? Int, 500)
            XCTAssertEqual(message.fields["led_off_time"] as? Int, 500)
            XCTAssertEqual(message.fields["loop_times"] as? Int, 1)
            XCTAssertEqual(message.fields["interval_time"] as? Int, 1000)
            XCTAssertEqual(message.route, "system.ledctrl")
        }
        XCTAssertEqual(StudioPrintControlCommand.chamberLight(on: true, node: "chamber_light")["led_mode"] as? String, "on")
    }

    func testFanAndAirDuctCommandsMatchBambuStudio() throws {
        let fan = StudioPrintControlCommand.fan(partID: 2, percent: 60)
        XCTAssertEqual(Set(fan.keys), ["command", "fan_index", "speed"])
        XCTAssertEqual(fan["command"] as? String, "set_fan"); XCTAssertEqual(fan["fan_index"] as? Int, 2)
        XCTAssertEqual(fan["speed"] as? Int, 60)
        let mode = StudioPrintControlCommand.airDuct(mode: 1)
        XCTAssertEqual(Set(mode.keys), ["command", "modeId", "submode"])
        XCTAssertEqual(mode["command"] as? String, "set_airduct"); XCTAssertEqual(mode["modeId"] as? Int, 1)
        XCTAssertEqual(mode["submode"] as? Int, -1, "Mode buttons send submode -1")
        XCTAssertEqual(StudioPrintControlCommand.airDuct(mode: 0, submode: 1)["submode"] as? Int, 1)
        // floor(step × 25.5) with a space before the newline (DevFan::command_control_fan).
        XCTAssertEqual(StudioPrintControlCommand.fanGcode(partID: 2, step: 6), "M106 P2 S153 \n")
        XCTAssertEqual(StudioPrintControlCommand.fanGcode(partID: 1, step: 10), "M106 P1 S255 \n")
        XCTAssertEqual(StudioPrintControlCommand.fanGcode(partID: 3, step: 0), "M106 P3 S0 \n")

        // No air duct: M106 for Parts / Aux / Exhaust (converse_to_duct).
        let legacy = try idle()
        XCTAssertEqual(legacy.fans.map(\.id), [1, 2, 3])
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .fan(partID: 1, step: 6), legacy))["param"] as? String,
                       "M106 P1 S153 \n")
        // An air duct on the new protocol: set_fan in percent.
        let duct = try report(#""gcode_state":"IDLE","device":{"airduct":{"modeCur":0,"subMode":0,"modeList":[{"modeId":0,"ctrl":[16,32],"off":[48]}],"parts":[{"id":16,"func":1,"state":0,"range":6553600},{"id":32,"func":2,"state":0,"range":6553600},{"id":48,"func":3,"state":0,"range":6553600}]}}"#)
        let set = try only(StudioPrintControlCommand.messages(for: .fan(partID: 2, step: 7), duct))
        XCTAssertEqual(set["command"] as? String, "set_fan"); XCTAssertEqual(set["speed"] as? Int, 70)
        let filter = try only(StudioPrintControlCommand.messages(for: .coolingFilter(on: true), duct))
        XCTAssertEqual(filter["modeId"] as? Int, 0); XCTAssertEqual(filter["submode"] as? Int, 1)
    }

    func testMotionCommandsMatchBambuStudio() throws {
        let x = StudioPrintControlCommand.jog(.x, millimetres: 10, coreXY: true)
        XCTAssertEqual(Set(x.keys), ["command", "axis", "dir", "mode"])
        XCTAssertEqual(x["command"] as? String, "xyz_ctrl"); XCTAssertEqual(x["axis"] as? String, "X")
        XCTAssertEqual(x["dir"] as? Int, 1); XCTAssertEqual(x["mode"] as? Int, 1, "10 mm steps are mode 1")
        let y = StudioPrintControlCommand.jog(.y, millimetres: -1, coreXY: true)
        XCTAssertEqual(y["dir"] as? Int, -1); XCTAssertEqual(y["mode"] as? Int, 0, "1 mm steps are mode 0")
        // CoreXY "bed up" is Z− and is not inverted; i3 printers invert Y and Z only.
        XCTAssertEqual(StudioPrintControlCommand.jog(.z, millimetres: -10, coreXY: true)["dir"] as? Int, -1)
        XCTAssertEqual(StudioPrintControlCommand.jog(.z, millimetres: -10, coreXY: false)["dir"] as? Int, 1)
        XCTAssertEqual(StudioPrintControlCommand.jog(.y, millimetres: 1, coreXY: false)["dir"] as? Int, -1)
        XCTAssertEqual(StudioPrintControlCommand.jog(.x, millimetres: 1, coreXY: false)["dir"] as? Int, 1)
        XCTAssertEqual(StudioPrintControlCommand.jogGcode(.x, millimetres: -10, coreXY: true),
                       "M211 S \nM211 X1 Y1 Z1\nM1002 push_ref_mode\nG91 \nG1 X-10.0 F3000\nM1002 pop_ref_mode\nM211 R\n")
        XCTAssertEqual(StudioPrintControlCommand.jogGcode(.z, millimetres: 1, coreXY: true),
                       "M211 S \nM211 X1 Y1 Z1\nM1002 push_ref_mode\nG91 \nG1 Z1.0 F900\nM1002 pop_ref_mode\nM211 R\n")
        XCTAssertEqual(StudioPrintControlCommand.home().count, 1)
        XCTAssertEqual(StudioPrintControlCommand.home()["command"] as? String, "back_to_center")
        XCTAssertEqual(StudioPrintControlCommand.homeGcode(printing: false), "G28 \n")
        XCTAssertEqual(StudioPrintControlCommand.homeGcode(printing: true), "G28 X\n")
        let extrude = StudioPrintControlCommand.extrude(extruderIndex: 1, millimetres: -10)
        XCTAssertEqual(Set(extrude.keys), ["command", "extruder_index", "length"])
        XCTAssertEqual(extrude["command"] as? String, "set_extrusion_length")
        XCTAssertEqual(extrude["extruder_index"] as? Int, 1); XCTAssertEqual(extrude["length"] as? Int, -10)
        XCTAssertEqual(StudioPrintControlCommand.extrudeGcode(millimetres: -10), "M83 \nG0 E-10.0 F900\n")

        // fun bit 38 / 32 choose MQTT; otherwise Bambu's G-code fallbacks.
        let fallback = try idle()
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .jog(.y, millimetres: 10), fallback))["param"] as? String,
                       "M211 S \nM211 X1 Y1 Z1\nM1002 push_ref_mode\nG91 \nG1 Y10.0 F3000\nM1002 pop_ref_mode\nM211 R\n")
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .home, fallback))["param"] as? String, "G28 \n")
        let capable = try report(#""gcode_state":"IDLE","cfg":"0","fun":"4100000000","aux":"0","stat":"0","# + dual)
        XCTAssertTrue(capable.mqttAxis); XCTAssertTrue(capable.mqttHoming)
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .jog(.y, millimetres: 10), capable))["command"] as? String, "xyz_ctrl")
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .home, capable))["command"] as? String, "back_to_center")
        // The extruder: set_extrusion_length on the new protocol, else G-code.
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .extrude(extruderID: 0, millimetres: 10), fallback))["command"] as? String,
                       "set_extrusion_length")
        let old = try report(#""gcode_state":"IDLE","# + dual, newProtocol: false)
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: .extrude(extruderID: 0, millimetres: 10), old))["param"] as? String,
                       "M83 \nG0 E10.0 F900\n")
    }

    // MARK: Limits

    func testH2CLimitsComeFromBambusPrinterProfile() throws {
        let h2c = try idle().limits
        XCTAssertEqual(h2c, .h2c)
        XCTAssertEqual(h2c.nozzle, 0...350)
        XCTAssertEqual(h2c.bed, 20...120)
        XCTAssertEqual(h2c.chamber, 0...65)
        XCTAssertEqual(h2c.chamberHeatingSwitch, 40)
        XCTAssertTrue(h2c.chamberEditable && h2c.chamberDisplayed && h2c.isSeriesO && h2c.isCoreXY && h2c.auxFan)
        // Official profile maxima remain the ceiling; lower live heater
        // caps must further restrict effective limits (SAFE-FLEET-004).
        let sent = try report(#""gcode_state":"IDLE","nozzle_temp_range":[0,300],"bed_temp_range":[0,100],"# + dual)
        var lower = StudioPrintControlLimits.h2c
        lower.nozzle = 0...300; lower.bed = 20...100
        XCTAssertEqual(sent.limits, lower)
        XCTAssertNil(sent.limits.validate(.nozzle(0), 0))
        XCTAssertNil(sent.limits.validate(.nozzle(0), 300))
        XCTAssertEqual(sent.limits.validate(.nozzle(0), 301), "The maximum temperature cannot exceed 300 °C.")
        XCTAssertNil(sent.limits.validate(.bed, 0))
        XCTAssertNil(sent.limits.validate(.bed, 100))
        XCTAssertEqual(sent.limits.validate(.bed, 101), "The maximum temperature cannot exceed 100 °C.")
        XCTAssertNil(h2c.validate(.nozzle(0), 0)); XCTAssertNil(h2c.validate(.nozzle(0), 350))
        XCTAssertEqual(h2c.validate(.nozzle(1), 351), "The maximum temperature cannot exceed 350 °C.")
        XCTAssertNil(h2c.validate(.bed, 0), "0 turns the bed off")
        XCTAssertEqual(h2c.validate(.bed, 10), "The minimum temperature should not be less than 20 °C.")
        XCTAssertNil(h2c.validate(.bed, 120))
        XCTAssertEqual(h2c.validate(.bed, 121), "The maximum temperature cannot exceed 120 °C.")
        XCTAssertNil(h2c.validate(.chamber, 65))
        XCTAssertEqual(h2c.validate(.chamber, 66), "The maximum temperature cannot exceed 65 °C.")
        // Other printers: the report, then Bambu's defaults.
        let other = try report(#""gcode_state":"IDLE","nozzle_temp_range":[20,280],"bed_temp_range":[0,100],"support_chamber_temp_edit":false"#,
                               model: "N7")
        XCTAssertEqual(other.limits.nozzle, 20...280)
        XCTAssertEqual(other.limits.bed, 20...100)
        XCTAssertFalse(other.limits.chamberEditable)
        XCTAssertNil(other.limits.chamberHeatingSwitch)
        XCTAssertEqual(StudioPrintControlGate.disabled("This printer doesn't accept a chamber temperature."),
                       StudioPrintControlRules.gate(.chamberTemperature(40), other))
        XCTAssertFalse(try report(#""gcode_state":"IDLE""#, model: "N2S").limits.isCoreXY)
    }

    // MARK: Report decoding

    func testReportDecodesBambusFields() throws {
        let idle = try self.idle()
        XCTAssertTrue(idle.newProtocol)
        XCTAssertNil(idle.speedLevel, "cfg bits 8-10 = 0 is no level")
        XCTAssertEqual(idle.chamberLightOn, false)
        XCTAssertTrue(idle.fdmMode)
        XCTAssertEqual(idle.extruderCount, 2)
        XCTAssertEqual(idle.currentExtruderID, 0)
        XCTAssertEqual(idle.nozzles[0], StudioPrintControlReport.Nozzle(temperature: 180, target: 0, hotendInstalled: true))
        XCTAssertEqual(idle.nozzles[1]?.hotendInstalled, true)
        XCTAssertEqual(idle.heaters, [.nozzle(1), .nozzle(0), .bed, .chamber])
        XCTAssertFalse(idle.mqttAxis || idle.mqttHoming || idle.mqttBedTemperature || idle.coolingFilterSupported)

        // cfg 0x380: bit 7 light on, bits 8-10 = 3 (Sport) win over spd_lvl.
        let flags = try report(#""gcode_state":"RUNNING","cfg":"380","fun":"40c100000000","aux":"0","stat":"1000000000","spd_lvl":1,"spd_mag":124,"job":{"job_state":6},"home_flag":-1066969960,"# + dual)
        XCTAssertEqual(flags.speedLevel, .sport)
        XCTAssertEqual(flags.speedPercent, 124)
        XCTAssertEqual(flags.chamberLightOn, true)
        XCTAssertTrue(flags.lampOffRecheck, "stat bit 36")
        XCTAssertTrue(flags.mqttHoming); XCTAssertTrue(flags.mqttAxis)
        XCTAssertTrue(flags.mqttBedTemperature); XCTAssertTrue(flags.coolingFilterSupported)
        XCTAssertEqual(flags.jobState, 6)
        XCTAssertEqual(flags.homeFlag, 0xC067_5498, "The real H2C's negative int32")
        XCTAssertFalse(flags.isHomed(.x)); XCTAssertFalse(flags.isHomed(.y)); XCTAssertFalse(flags.isHomed(.z))
        XCTAssertFalse(flags.allAxesReportedHomed)
        XCTAssertTrue(try self.idle(#""home_flag":0,"#).isHomed(.z), "A home_flag of 0 counts as homed")
        let homed = try self.idle(#""home_flag":7,"#)
        XCTAssertTrue(homed.allAxesReportedHomed)
        XCTAssertEqual(try report(#""gcode_state":"IDLE","job":{"job_state":10}"#).jobState, 8, "Finishing reads as Finish")

        // Old protocol: spd_lvl and lights_report ("flashing" is on).
        let old = try report(#""gcode_state":"IDLE","spd_lvl":4,"lights_report":[{"node":"work_light","mode":"off"},{"node":"chamber_light","mode":"flashing"}],"stat":"1000000000","# + dual,
                             newProtocol: false)
        XCTAssertFalse(old.newProtocol)
        XCTAssertEqual(old.speedLevel, .ludicrous)
        XCTAssertEqual(old.chamberLightOn, true)
        XCTAssertFalse(old.lampOffRecheck, "stat is read in parse_new_info only")
        // device.type: laser / cutting mode is not FDM.
        XCTAssertFalse(try report(#""gcode_state":"IDLE","device":{"type":16}"#).fdmMode)
        XCTAssertTrue(try report(#""gcode_state":"IDLE","device":{"type":1}"#).fdmMode)
        // Switching extruders (current 0xF) has no active extruder; bits 4-7 = 1 is the left one.
        XCTAssertNil(try report(#""gcode_state":"IDLE","device":{"extruder":{"state":242,"info":[{"id":0,"info":8,"temp":30},{"id":1,"info":8,"temp":30}]}}"#).currentExtruderID)
        XCTAssertEqual(try report(#""gcode_state":"IDLE","device":{"extruder":{"state":18,"info":[{"id":0,"info":8,"temp":30},{"id":1,"info":8,"temp":30}]}}"#).currentExtruderID, 1)
        // Hotend not mounted: info bit 3 clear.
        XCTAssertEqual(try report(#""gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0,"info":6,"temp":30},{"id":1,"info":8,"temp":30}]}}"#).nozzles[0]?.hotendInstalled, false)
    }

    func testAirDuctAndLegacyFansDecodeLikeDevFan() throws {
        // Series O keeps the first two modeList entries; ctrl / off IDs are >> 4; doors are not fans.
        let json = #""gcode_state":"IDLE","device":{"airduct":{"modeCur":0,"subMode":1,"modeList":[{"modeId":1,"ctrl":[16],"off":[]},{"modeId":0,"ctrl":[16,32],"off":[48]},{"modeId":3,"ctrl":[16],"off":[]}],"parts":[{"id":16,"func":1,"state":65,"range":6553600},{"id":32,"func":2,"state":0,"range":6553600},{"id":48,"func":3,"state":100,"range":6553600},{"id":97,"func":1,"state":0,"range":0},{"id":96,"func":6,"state":30,"range":6553600}]}}"#
        let duct = try XCTUnwrap(try report(json).airDuct)
        XCTAssertEqual(duct.modes.map(\.id), [0, 1], "Sorted by ID; the third entry is dropped on series O")
        XCTAssertEqual(duct.modes.first?.controlled, [1, 2]); XCTAssertEqual(duct.modes.first?.off, [3])
        XCTAssertEqual(duct.currentMode, 0); XCTAssertTrue(duct.isCooling); XCTAssertTrue(duct.filterOn)
        XCTAssertEqual(duct.parts.first, StudioPrintControlAirDuct.Part(type: 0, id: 1, function: 1, speed: 65, rangeStart: 0, rangeEnd: 100))
        XCTAssertEqual(duct.parts[3].type, 1, "id 97 = door 6")
        let fans = try report(json).fans
        XCTAssertEqual(fans.map(\.id), [1, 2, 3, 6])
        XCTAssertEqual(fans.map(\.step), [6, 0, 10, 3], "state / 10")
        XCTAssertEqual(fans.map(\.status), [.adjustable, .adjustable, .off, .automatic])
        XCTAssertEqual(fans.map(\.name), ["Parts", "Aux", "Exhaust", "Heat"])
        XCTAssertTrue(try report(json).fansUseAirDuct)
        // The exhaust mode (2) is never offered.
        let exhaust = try XCTUnwrap(try report(#""gcode_state":"IDLE","device":{"airduct":{"modeCur":1,"modeList":[{"modeId":2},{"modeId":1}],"parts":[]}}"#).airDuct)
        XCTAssertEqual(exhaust.modes.map(\.id), [1])
        // The air duct is read on the new protocol only.
        XCTAssertNil(try report(json, newProtocol: false).airDuct)

        // Legacy fan_gear bytes (0-255) → steps round(v / 25.5).
        let gear = try report(#""gcode_state":"IDLE","fan_gear":16744473"#)
        XCTAssertEqual(gear.fans.map(\.step), [1, 5, 10])
        XCTAssertFalse(gear.fansUseAirDuct)
        // Or the 0-15 strings: round(floor(x / 1.5) × 25.5); absent is 0.
        let strings = try report(#""gcode_state":"IDLE","cooling_fan_speed":"15","big_fan1_speed":"7""#)
        XCTAssertEqual(strings.fans.map(\.step), [10, 4, 0])
        XCTAssertEqual(strings.fans.map(\.status), [.adjustable, .adjustable, .adjustable])
    }

    // MARK: Enable rules

    func testJobControlsFollowBambusPrintingState() throws {
        let idle = try self.idle()
        for action in [StudioPrintControlAction.pause, .resume, .stop] {
            XCTAssertTrue(StudioPrintControlRules.gate(action, idle).isDisabled, "\(action) while idle")
        }
        XCTAssertEqual(StudioPrintControlRules.gate(.speed(.sport), idle), .disabled("This only takes effect during printing."))

        let running = try state("RUNNING")
        // Bambu's Status panel sends pause, resume, speed and temperatures on the tap;
        // only "Cancel print" asks.
        XCTAssertEqual(StudioPrintControlRules.gate(.pause, running), .direct)
        XCTAssertTrue(StudioPrintControlRules.gate(.resume, running).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.stop, running), .confirm)
        XCTAssertEqual(StudioPrintControlRules.gate(.speed(.sport), running), .direct)
        XCTAssertTrue(StudioPrintControlRules.gate(.jog(.x, millimetres: 1), running).isDisabled, "No moves while printing")
        XCTAssertTrue(StudioPrintControlRules.gate(.home, running).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.extrude(extruderID: 0, millimetres: 10), running).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.bedTemperature(60), running), .direct, "Temperatures stay available")

        let paused = try state("PAUSE")
        XCTAssertEqual(StudioPrintControlRules.gate(.resume, paused), .direct)
        XCTAssertTrue(StudioPrintControlRules.gate(.pause, paused).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.stop, paused), .confirm)
        XCTAssertEqual(StudioPrintControlRules.gate(.jog(.x, millimetres: 10), paused), .direct, "Moves are allowed while paused")
        let laser = try state("PAUSE", #""job_attr":32,"#)
        XCTAssertTrue(laser.resumeBlockedOnPrinter)
        XCTAssertEqual(StudioPrintControlRules.gate(.resume, laser), .disabled(StudioPrinterSnapshot.resumeOnPrinterText))

        let preparing = try state("PREPARE")
        XCTAssertTrue(StudioPrintControlRules.gate(.pause, preparing).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.stop, preparing).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.speed(.silent), preparing), .direct, "is_in_printing includes PREPARE")
        XCTAssertTrue(StudioPrintControlRules.gate(.jog(.y, millimetres: 1), preparing).isDisabled)

        XCTAssertTrue(StudioPrintControlRules.gate(.pause, try state("RUNNING", #""job":{"job_state":6},"#)).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.stop, try state("RUNNING", #""job":{"job_state":11},"#)).isDisabled)
        let calibrating = try state("RUNNING", #""gcode_file":"auto_cali_for_user.gcode","stg_cur":2,"#)
        XCTAssertTrue(calibrating.calibrating)
        XCTAssertTrue(StudioPrintControlRules.gate(.pause, calibrating).isDisabled)
        let sport = try state("RUNNING", #""cfg":"300","fun":"0","aux":"0","stat":"0","#)
        XCTAssertTrue(StudioPrintControlRules.gate(.speed(.sport), sport).isDisabled, "Already at this level")
    }

    func testMotionAndExtruderGates() throws {
        let unhomed = try idle(#""home_flag":-1066969960,"#)
        XCTAssertEqual(StudioPrintControlRules.gate(.jog(.x, millimetres: 10), unhomed), .needsHoming)
        XCTAssertEqual(StudioPrintControlRules.gate(.jog(.z, millimetres: -1), unhomed), .needsHoming, "Z is checked before sending")
        XCTAssertEqual(StudioPrintControlRules.gate(.home, unhomed), .confirm, "Bambu asks before auto homing")
        let partly = try idle(#""home_flag":1,"#)
        XCTAssertEqual(StudioPrintControlRules.gate(.jog(.x, millimetres: 1), partly), .direct, "A homed axis moves on the tap")
        XCTAssertEqual(StudioPrintControlRules.gate(.jog(.y, millimetres: 1), partly), .needsHoming)
        XCTAssertTrue(StudioPrintControlRules.gate(.jog(.x, millimetres: 5), partly).isDisabled, "Only 1 and 10 mm")

        let idle = try self.idle()
        XCTAssertEqual(StudioPrintControlRules.gate(.extrude(extruderID: 0, millimetres: 10), idle), .direct, "Right is active at 180 °C")
        XCTAssertEqual(StudioPrintControlRules.gate(.extrude(extruderID: 0, millimetres: -10), idle), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.extrude(extruderID: 1, millimetres: 10), idle),
                       .notice(title: "Warning", message: StudioPrintControlRules.heatFirstText), "Only the active extruder")
        let cold = try report(#""gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":169},{"id":1,"info":8,"temp":26}]}}"#)
        XCTAssertEqual(StudioPrintControlRules.gate(.extrude(extruderID: 0, millimetres: 10), cold),
                       .notice(title: "Warning", message: "Heat the nozzle above 170 °C before loading or unloading filament."))
        XCTAssertTrue(StudioPrintControlRules.gate(.extrude(extruderID: 0, millimetres: 5), idle).isDisabled)
    }

    func testTemperatureLightAndFanGates() throws {
        let idle = try self.idle()
        XCTAssertEqual(StudioPrintControlRules.gate(.nozzleTemperature(extruderID: 1, celsius: 220), idle), .direct)
        XCTAssertTrue(StudioPrintControlRules.gate(.nozzleTemperature(extruderID: 1, celsius: 351), idle).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.nozzleTemperature(extruderID: 2, celsius: 200), idle).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.bedTemperature(15), idle).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.bedTemperature(0), idle), .direct)
        // StatusPanel: at or above the heating switch (40 °C) outside heating mode Bambu asks first.
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberTemperature(65), idle), .direct, "Owner rule: one tap, with an inline note")
        XCTAssertEqual(StudioPrintControlRules.inlineNote(.chamberTemperature(65), idle), StudioPrintControlRules.chamberHeatingNote)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberTemperature(35), idle), .direct)
        let noHotend = try report(#""gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":30},{"id":1,"info":0,"temp":30}]}}"#)
        XCTAssertEqual(StudioPrintControlRules.gate(.nozzleTemperature(extruderID: 1, celsius: 200), noHotend),
                       .notice(title: "Warning", message: "Left extruder hotend not detected. Cannot set nozzle temperature."))

        // Chamber: blocked in cooling mode while printing; heating-mode switch announced at 40 °C.
        let duct = #""device":{"airduct":{"modeCur":0,"subMode":0,"modeList":[{"modeId":0,"ctrl":[16],"off":[48]},{"modeId":1,"ctrl":[16],"off":[]}],"parts":[{"id":16,"func":1,"state":40,"range":6553600},{"id":32,"func":2,"state":0,"range":6553600},{"id":48,"func":3,"state":0,"range":6553600}]},"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":200},{"id":1,"info":8,"temp":26}]}}"#
        let printing = try report(#""gcode_state":"RUNNING","cfg":"0","fun":"400000000000","aux":"0","stat":"0","# + duct)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberTemperature(45), printing),
                       .notice(title: "Warning", message: "Chamber temperature cannot be changed in cooling mode while printing."))
        let idleDuct = try report(#""gcode_state":"IDLE","cfg":"0","fun":"400000000000","aux":"0","stat":"0","# + duct)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberTemperature(45), idleDuct), .direct, "Owner rule: heating-mode switch is one tap")
        XCTAssertEqual(StudioPrintControlRules.inlineNote(.chamberTemperature(45), idleDuct), "The chamber switches to heating mode.")
        XCTAssertNil(StudioPrintControlRules.inlineNote(.chamberTemperature(39), idleDuct))
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberTemperature(39), idleDuct), .direct, "Below the switch it is set on the tap")
        XCTAssertTrue(StudioPrintControlAction.chamberTemperature(45).prompt(idleDuct).message.contains("fans switch to heating mode"))
        XCTAssertFalse(StudioPrintControlAction.chamberTemperature(39).prompt(idleDuct).message.contains("heating mode"))

        // Air duct modes: the current one is disabled; another is refused while printing.
        XCTAssertTrue(StudioPrintControlRules.gate(.airDuctMode(0), idleDuct).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.airDuctMode(1), idleDuct), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.airDuctMode(1), printing),
                       .notice(title: "Warning", message: "The selected material only supports the current fan mode, and it can't be changed during printing."))
        XCTAssertEqual(StudioPrintControlRules.gate(.coolingFilter(on: true), idleDuct), .direct, "fun bit 46 in cooling mode")
        XCTAssertEqual(StudioPrintControlRules.gate(.coolingFilter(on: true), printing), .direct, "Owner rule: one tap during a print")
        XCTAssertEqual(StudioPrintControlRules.inlineNote(.coolingFilter(on: true), printing), StudioPrintControlRules.filterTip)
        XCTAssertNil(StudioPrintControlRules.inlineNote(.coolingFilter(on: true), idleDuct))
        XCTAssertEqual(StudioPrintControlRules.gate(.coolingFilter(on: false), printing), .direct)
        XCTAssertTrue(StudioPrintControlRules.gate(.airDuctMode(2), idleDuct).isDisabled, "Exhaust is never offered")
        // Fans: off / auto parts cannot be set; the slider owns duplicate suppression.
        XCTAssertEqual(StudioPrintControlRules.gate(.fan(partID: 1, step: 5), idleDuct), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.fan(partID: 1, step: 5), printing), .direct, "Owner rule: one tap during a print")
        XCTAssertEqual(StudioPrintControlRules.inlineNote(.fan(partID: 1, step: 5), printing), "Fan changes during a print can affect quality.")
        XCTAssertNil(StudioPrintControlRules.inlineNote(.fan(partID: 1, step: 5), idleDuct))
        XCTAssertEqual(StudioPrintControlRules.gate(.fan(partID: 1, step: 4), idleDuct), .direct,
                       "An explicit reversal must pass even while telemetry still shows its target")
        XCTAssertEqual(StudioPrintControlRules.gate(.fan(partID: 3, step: 5), idleDuct), .disabled("This fan is off in the current mode."))
        XCTAssertEqual(StudioPrintControlRules.gate(.fan(partID: 2, step: 5), idleDuct),
                       .disabled("The printer controls this fan in the current mode."))
        XCTAssertTrue(StudioPrintControlRules.gate(.fan(partID: 1, step: 11), idleDuct).isDisabled)

        // The light: no confirmation, except Bambu's AI-monitoring recheck when turning it off.
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberLight(on: true), idle), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberLight(on: false), idle), .direct)
        let recheck = try state("RUNNING", #""cfg":"80","fun":"0","aux":"0","stat":"1000000000","#)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberLight(on: false), recheck), .direct, "Owner rule: one tap")
        XCTAssertEqual(StudioPrintControlRules.inlineNote(.chamberLight(on: false), recheck), "AI monitoring needs the light. It is off until you turn the light on.")
        XCTAssertNil(StudioPrintControlRules.inlineNote(.chamberLight(on: true), recheck))
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberLight(on: true), recheck), .direct)
        let laser = try report(#""gcode_state":"IDLE","device":{"type":16}"#)
        XCTAssertTrue(StudioPrintControlRules.gate(.chamberLight(on: true), laser).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.fan(partID: 1, step: 5), laser).isDisabled)
    }

    // MARK: Confirmations

    func testConfirmationsSayWhatWillHappen() throws {
        let idle = try self.idle()
        XCTAssertEqual(StudioPrintControlAction.nozzleTemperature(extruderID: 0, celsius: 150).prompt(idle).title,
                       "Set the right nozzle to 150 °C?", "Below the reported 180 °C")
        let heat = StudioPrintControlAction.nozzleTemperature(extruderID: 1, celsius: 220).prompt(idle)
        XCTAssertEqual(heat.title, "Heat the left nozzle to 220 °C?")
        XCTAssertEqual(heat.confirm, "Heat")
        XCTAssertEqual(heat.tag, "nozzle")
        XCTAssertEqual(StudioPrintControlAction.nozzleTemperature(extruderID: 0, celsius: 0).prompt(idle).title,
                       "Turn off the right nozzle heater?")
        XCTAssertEqual(StudioPrintControlAction.bedTemperature(60).prompt(idle).title, "Heat the bed to 60 °C?")
        let stop = StudioPrintControlAction.stop.prompt(idle)
        XCTAssertEqual(stop, StudioPrintControlPrompt(title: "Cancel print", message: "Are you sure you want to stop this print?",
                                                      confirm: "Yes", cancel: "No", destructive: true, tag: "stop"))
        XCTAssertEqual(StudioPrintControlAction.home.prompt(idle).title, "Auto homing")
        XCTAssertEqual(StudioPrintControlAction.home.prompt(idle).confirm, "Homing")
        XCTAssertEqual(StudioPrintControlAction.jog(.z, millimetres: -10).prompt(idle).title, "Move the bed up 10 mm?")
        XCTAssertEqual(StudioPrintControlAction.jog(.z, millimetres: 1).prompt(idle).title, "Move the bed down 1 mm?")
        XCTAssertEqual(StudioPrintControlAction.jog(.x, millimetres: -10).prompt(idle).title, "Move the toolhead −10 mm on X?")
        XCTAssertEqual(StudioPrintControlAction.extrude(extruderID: 0, millimetres: 10).prompt(idle).title,
                       "Extrude 10 mm of filament from the right nozzle?")
        XCTAssertEqual(StudioPrintControlAction.extrude(extruderID: 0, millimetres: -10).prompt(idle).tag, "retract")
        let lightOff = StudioPrintControlAction.chamberLight(on: false).prompt(idle)
        XCTAssertEqual(lightOff.confirm, "Still turn it Off"); XCTAssertEqual(lightOff.cancel, "Keep it On")
        XCTAssertEqual(StudioPrintControlAction.fan(partID: 1, step: 6).prompt(try state("RUNNING")).confirm, "Change Anyway")
        XCTAssertEqual(StudioPrintControlAction.fan(partID: 1, step: 6).prompt(idle).title, "Set the Parts fan to 60 %?")
        XCTAssertEqual(StudioPrintControlAction.speed(.ludicrous).prompt(idle).title, "Switch the print speed to Ludicrous?")
    }

    // MARK: Expectations

    func testOnlyTheReportConfirmsAChange() throws {
        let idle = try self.idle()
        XCTAssertEqual(StudioPrintControlExpectation.observe(.nozzleTemperature(extruderID: 1, celsius: 220), idle).met, false)
        let heated = try report(#""gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":180},{"id":1,"info":8,"temp":14417946}]}}"#)
        let observed = StudioPrintControlExpectation.observe(.nozzleTemperature(extruderID: 1, celsius: 220), heated)
        XCTAssertEqual(observed.met, true)
        XCTAssertEqual(observed.text, "Left nozzle 26 °C, target 220 °C")
        XCTAssertEqual(StudioPrintControlExpectation.observe(.pause, try state("PAUSE")).met, true)
        XCTAssertEqual(StudioPrintControlExpectation.observe(.pause, try state("RUNNING")).met, false)
        XCTAssertEqual(StudioPrintControlExpectation.observe(.stop, try state("FAILED")).met, true)
        XCTAssertEqual(StudioPrintControlExpectation.observe(.chamberLight(on: false), idle).met, true)
        XCTAssertEqual(StudioPrintControlExpectation.observe(.home, idle).met, false, "home_flag 0 is not a report of homing")
        XCTAssertEqual(StudioPrintControlExpectation.observe(.home, try self.idle(#""home_flag":7,"#)).met, true)
        XCTAssertNil(StudioPrintControlExpectation.observe(.jog(.x, millimetres: 1), idle).met, "Position is not reported")
        XCTAssertNil(StudioPrintControlExpectation.observe(.extrude(extruderID: 0, millimetres: 10), idle).met)
    }

    func testChamberReplyErrnoTexts() {
        XCTAssertEqual(StudioPrintControlCommand.chamberReply(["command": "set_ctt", "errno": -2]),
                       .refused("PLA, PETG or TPU is loaded. The chamber can't be heated, to avoid clogs."))
        if case .notice(let text)? = StudioPrintControlCommand.chamberReply(["command": "set_ctt", "errno": -4]) {
            XCTAssertTrue(text.contains("target chamber temperature will automatically be set to 0"))
        } else { XCTFail("errno -4 is a notice") }
        XCTAssertNil(StudioPrintControlCommand.chamberReply(["command": "set_ctt", "result": "success"]))
        XCTAssertNil(StudioPrintControlCommand.chamberReply(["command": "set_ctt", "errno": 0]))
    }

    // MARK: Status after the answer

    func testStatusOnlyClaimsAChangeTheReportShowsAfterTheCommand() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let unhomed = try idle(#""home_flag":-1066969960,"#)
        let homed = try idle(#""home_flag":7,"#)
        // Already homed before the command: the report can't confirm this homing.
        guard case .unobservable(let text) = StudioPrintControlExpectation.status(.home, report: homed, before: homed,
                                                                                 answeredAt: t0, reportedAt: nil, now: t0) else {
            return XCTFail("Homing over an already-homed report must not be shown as reported")
        }
        XCTAssertTrue(text.contains("can't confirm this homing"))
        XCTAssertTrue(text.contains("Check the printer or the camera"))
        // Not homed → homed is a reported change.
        XCTAssertEqual(StudioPrintControlExpectation.status(.home, report: homed, before: unhomed, answeredAt: t0, reportedAt: nil, now: t0),
                       .reported("All axes homed"))
        XCTAssertEqual(StudioPrintControlExpectation.status(.home, report: unhomed, before: unhomed, answeredAt: t0, reportedAt: nil,
                                                            now: t0 + 5), .waiting("Axes not reported as homed yet"))
        XCTAssertEqual(StudioPrintControlExpectation.status(.home, report: unhomed, before: unhomed, answeredAt: t0, reportedAt: nil,
                                                            now: t0 + 31), .notReported("Axes not reported as homed yet"))
        // Any value already reported before the command is not a confirmation either.
        let lightOn = try idle(#""cfg":"80","fun":"0","aux":"0","stat":"0","#)
        guard case .unobservable(let light) = StudioPrintControlExpectation.status(.chamberLight(on: true), report: lightOn, before: lightOn,
                                                                                  answeredAt: t0, reportedAt: nil, now: t0) else {
            return XCTFail("The light was already on")
        }
        XCTAssertTrue(light.contains("already reported this before the command"))
        XCTAssertEqual(StudioPrintControlExpectation.status(.chamberLight(on: true), report: lightOn, before: try idle(), answeredAt: t0,
                                                            reportedAt: nil, now: t0), .reported("Chamber light on"))
        // Position is never reported.
        guard case .unobservable = StudioPrintControlExpectation.status(.jog(.x, millimetres: 1), report: homed, before: homed,
                                                                       answeredAt: t0, reportedAt: nil, now: t0) else {
            return XCTFail("Moves can't be confirmed by the report")
        }
    }

    func testAChangeReportedOnceStaysNeutralWhenThePrinterChangesLater() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let running = try state("RUNNING"), paused = try state("PAUSE")
        XCTAssertEqual(StudioPrintControlExpectation.status(.pause, report: paused, before: running, answeredAt: t0, reportedAt: nil, now: t0),
                       .reported("Paused"))
        // Resumed on the touchscreen after the pause was reported.
        XCTAssertEqual(StudioPrintControlExpectation.status(.pause, report: running, before: running, answeredAt: t0, reportedAt: t0 + 2,
                                                            now: t0 + 60), .reportedEarlier(at: t0 + 2, now: "Printing"))
        // Never reported at all: after the wait it says so.
        XCTAssertEqual(StudioPrintControlExpectation.status(.pause, report: running, before: running, answeredAt: t0, reportedAt: nil,
                                                            now: t0 + 60), .notReported("Printing"))
        XCTAssertEqual(StudioPrintControlExpectation.status(.pause, report: running, before: running, answeredAt: t0, reportedAt: nil,
                                                            now: t0 + 29), .waiting("Printing"))
    }

    // MARK: Temperature setter

    func testTemperatureEditorStartsFromTheReportOrTheLoadedSpool() throws {
        let ams = #""ams":{"ams":[{"id":"0","info":"1003","tray":[{"id":"0","tray_type":"PLA"},{"id":"1","tray_type":"PLA","tray_info_idx":"GFA01","tray_color":"161616FF","nozzle_temp_min":"190","nozzle_temp_max":"230"},{"id":"2","tray_type":"PC","tray_info_idx":"GFC00","tray_color":"FFFFFFFF","nozzle_temp_min":"400","nozzle_temp_max":"420"}]}]},"bed_temper":24,"bed_target_temper":0,"chamber_temper":26"#
        func printer(right: Int, rightTarget: Int = 0) throws -> StudioPrinterSnapshot {
            try snapshot(#""gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":"# + String(180 | (rightTarget << 16))
                         + #","snow":"# + String(right) + #"},{"id":1,"info":8,"temp":26,"snow":65535}]}},"# + ams)
        }
        let loaded = try printer(right: 1)
        XCTAssertEqual(StudioPrintControlHeater.nozzle(0).suggestedTarget(loaded), 210, "A2 PLA 190–230 °C")
        XCTAssertEqual(StudioPrintControlHeater.nozzle(1).suggestedTarget(loaded), 220, "Nothing loaded on the left")
        XCTAssertEqual(StudioPrintControlHeater.bed.suggestedTarget(loaded), 60)
        XCTAssertEqual(StudioPrintControlHeater.chamber.suggestedTarget(loaded), 35)
        XCTAssertEqual(StudioPrintControlHeater.nozzle(0).suggestedTarget(try printer(right: 1, rightTarget: 250)), 250,
                       "A reported target wins")
        XCTAssertEqual(StudioPrintControlHeater.nozzle(0).suggestedTarget(try printer(right: 2)), 220,
                       "A midpoint beyond the 350 °C limit isn't offered")
        let bedOn = try snapshot(#""gcode_state":"IDLE","bed_temper":40,"bed_target_temper":55"#)
        XCTAssertEqual(StudioPrintControlHeater.bed.suggestedTarget(bedOn), 55)
        // Tile IDs for the page's Temperatures card.
        XCTAssertEqual(StudioPrintControlHeater.nozzle(0).accessibilityID(extruderCount: 2), "controls.temp.nozzle.right")
        XCTAssertEqual(StudioPrintControlHeater.nozzle(1).accessibilityID(extruderCount: 2), "controls.temp.nozzle.left")
        XCTAssertEqual(StudioPrintControlHeater.nozzle(0).accessibilityID(extruderCount: 1), "controls.temp.nozzle")
        XCTAssertEqual(StudioPrintControlHeater.bed.accessibilityID(extruderCount: 2), "controls.temp.bed")
        XCTAssertEqual(StudioPrintControlHeater.chamber.accessibilityID(extruderCount: 2), "controls.temp.chamber")
    }

    // MARK: Simulated H2C

    #if targetEnvironment(simulator)
    @MainActor
    func testSimulatedPrinterAppliesThePanelsCommands() throws {
        let fixture = StudioFilamentUIFixture()
        fixture.report = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(StudioFilamentUIFixture.initial.utf8))
            as? [String: Any])?["print"] as? [String: Any])
        func send(_ envelope: String, _ fields: [String: Any]) -> (handled: Bool, reply: [String: Any]) {
            var reply: [String: Any] = ["command": fields["command"] ?? "", "sequence_id": "1", "result": "success"]
            let handled = StudioFilamentUIFixture.printControlFixture(fixture, envelope, fields["command"] as? String ?? "", fields, &reply)
            return (handled, reply)
        }
        func decoded() throws -> StudioPrintControlReport {
            var reducer = StudioPrinterTelemetryReducer()
            let data = try JSONSerialization.data(withJSONObject: ["print": fixture.report])
            return StudioPrintControlReport(try XCTUnwrap(try reducer.consume(data)))
        }

        XCTAssertTrue(send("print", StudioPrintControlCommand.nozzleTemperature(extruderIndex: 1, celsius: 220)).handled)
        XCTAssertEqual(try decoded().nozzles[1]?.target, 220)
        XCTAssertTrue(send("print", StudioPrintControlCommand.printSpeed(.sport)).handled)
        XCTAssertEqual(try decoded().speedLevel, .sport)
        for message in StudioPrintControlCommand.messages(for: .chamberLight(on: true), try decoded()) {
            XCTAssertTrue(send(message.envelope, message.fields).handled)
        }
        XCTAssertEqual(try decoded().chamberLightOn, true)
        // The fixture's fun lacks bits 38 / 39 / 32, so Bambu's G-code fallbacks are used and understood.
        for message in StudioPrintControlCommand.messages(for: .bedTemperature(60), try decoded()) {
            XCTAssertTrue(send(message.envelope, message.fields).handled)
        }
        XCTAssertEqual(try decoded().bedTarget, 60)
        for message in StudioPrintControlCommand.messages(for: .home, try decoded()) {
            XCTAssertTrue(send(message.envelope, message.fields).handled)
        }
        XCTAssertTrue(try decoded().allAxesReportedHomed)
        for message in StudioPrintControlCommand.messages(for: .fan(partID: 2, step: 6), try decoded()) {
            XCTAssertTrue(send(message.envelope, message.fields).handled)
        }
        XCTAssertEqual(try decoded().fans.first { $0.id == 2 }?.step, 6)
        let chamber = send("print", StudioPrintControlCommand.chamberTemperature(30))
        XCTAssertEqual(chamber.reply["errno"] as? Int, -4, "Below 40 °C the printer sets 0")
        XCTAssertEqual(try decoded().chamberTarget, 0)
        // Idle: pause is refused, never faked.
        let pause = send("print", StudioPrintControlCommand.pause())
        XCTAssertTrue(pause.handled); XCTAssertEqual(pause.reply["result"] as? String, "fail")
        XCTAssertEqual(try decoded().state, "IDLE")
        fixture.report["gcode_state"] = "RUNNING"
        XCTAssertTrue(send("print", StudioPrintControlCommand.pause()).handled)
        XCTAssertEqual(try decoded().state, "PAUSE")
        XCTAssertTrue(send("print", StudioPrintControlCommand.resume()).handled)
        XCTAssertEqual(try decoded().state, "RUNNING")
        XCTAssertTrue(send("print", StudioPrintControlCommand.stop()).handled)
        XCTAssertEqual(try decoded().state, "FAILED")

        // Other features' commands are left alone.
        XCTAssertFalse(send("print", ["command": "ams_control", "param": "resume"]).handled)
        XCTAssertFalse(send("print", ["command": "print_option", "auto_switch_filament": true]).handled)
        XCTAssertFalse(send("print", ["command": "resume", "err": "50348044", "job_id": "1", "param": "reserve"]).handled)
        XCTAssertFalse(send("print", ["command": "gcode_line", "param": "M400\n"]).handled)
    }

    @MainActor
    func testSimulatedTemperaturesMoveTowardsTargets() {
        var report: [String: Any] = ["bed_temper": 24, "bed_target_temper": 60, "chamber_temper": 26, "ctt": 0,
                                     "device": ["extruder": ["info": [["id": 0, "temp": 26 | (220 << 16)]]]]]
        XCTAssertTrue(StudioPrintControlSimulator.stepTemperatures(&report))
        XCTAssertEqual(report["bed_temper"] as? Int, 28)
        let info = ((report["device"] as? [String: Any])?["extruder"] as? [String: Any])?["info"] as? [[String: Any]]
        XCTAssertEqual((info?.first?["temp"] as? Int).map { $0 & 0xFFFF }, 41)
    }
    #endif

    // MARK: Redesign E2

    func testOnlyStopAndHomeAskAmongTheControls() throws {
        let running = try state("RUNNING")
        XCTAssertEqual(StudioPrintControlRules.gate(.stop, running), .confirm)
        let unhomed = try idle(#""home_flag":0,"#)
        XCTAssertEqual(StudioPrintControlRules.gate(.home, unhomed), .confirm)
        XCTAssertEqual(StudioPrintControlRules.gate(.pause, running), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberLight(on: true), running), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.chamberLight(on: false), running), .direct)
        // Out of range is still refused (the editor shows the error; nothing is sent).
        XCTAssertTrue(StudioPrintControlRules.gate(.bedTemperature(500), running).isDisabled)
    }

    @MainActor
    func testJogIdentifiersIncludeTheStep() {
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.x, 10), "controls.jog.xPlus10")
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.x, 1), "controls.jog.xPlus1")
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.x, -10), "controls.jog.xMinus10")
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.y, 1), "controls.jog.yPlus1")
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.y, -1), "controls.jog.yMinus1")
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.z, -10), "controls.jog.bedUp10", "Z− raises the bed")
        XCTAssertEqual(StudioPrintControlPanel.jogIdentifier(.z, 1), "controls.jog.bedDown1")
    }

    // MARK: Device backlog (2026-10-20)

    func testFourTemperatureTilesUseShortNozzleTitlesButKeepFullNames() throws {
        let dualReport = try idle()
        XCTAssertEqual(dualReport.shortTitle(.nozzle(1)), "Left")
        XCTAssertEqual(dualReport.shortTitle(.nozzle(0)), "Right")
        XCTAssertEqual(dualReport.title(.nozzle(0)), "Right nozzle", "VoiceOver and the editor keep the full name")
        XCTAssertEqual(dualReport.shortTitle(.bed), "Bed")
    }

    @MainActor
    func testOnlyAPlainReportedSuccessClearsItself() {
        let at = Date()
        var success = StudioPrintControlOutcome(id: UUID(), action: .speed(.sport), phase: .answered(notice: nil, at: at))
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(success), "Not until the report shows the change")
        success.reportedAt = at
        XCTAssertTrue(StudioPrintControlStatusView.clearsItself(success))
        var notice = StudioPrintControlOutcome(id: UUID(), action: .speed(.sport), phase: .answered(notice: "Note", at: at))
        notice.reportedAt = at
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(notice), "Notices stay until dismissed")
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(.init(id: UUID(), action: .speed(.sport), phase: .failed("No"))))
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(.init(id: UUID(), action: .speed(.sport), phase: .sending)))
        XCTAssertEqual(StudioPrintControlStatusView.successLingerSeconds, 4)
    }

    func testTemperatureStatusNeverCallsAnUnknownTargetOffOrInventsHeating() {
        typealias P = StudioPrintControlPresentation
        XCTAssertEqual(P.temperatureStatus(current: 24, target: nil), "Target not reported")
        XCTAssertEqual(P.temperatureStatus(current: nil, target: nil), "Target not reported")
        XCTAssertEqual(P.temperatureStatus(current: 80, target: 0), "Off · still hot, cooling", "A hot heater never reads just Off")
        XCTAssertEqual(P.temperatureStatus(current: 30, target: 0), "Off")
        XCTAssertEqual(P.temperatureStatus(current: 80, target: 0, isCurrent: false), "Off")
        XCTAssertEqual(P.temperatureStatus(current: nil, target: 210), "Target 210°")
        XCTAssertFalse(P.isHeating(current: nil, target: 210))
        XCTAssertEqual(P.temperatureStatus(current: 100, target: 210), "→ 210° · heating")
        XCTAssertTrue(P.isHeating(current: 100, target: 210))
        XCTAssertEqual(P.temperatureStatus(current: 208, target: 210), "Target 210°")
        XCTAssertEqual(P.temperatureStatus(current: 230, target: 210), "→ 210° · cooling")
        XCTAssertFalse(P.isHeating(current: 230, target: 210))
    }

    func testRetainedTemperaturesShowNeutralTargetsWithoutCurrentHeatingOrCoolingClaims() {
        typealias P = StudioPrintControlPresentation
        XCTAssertEqual(P.temperatureStatus(current: 100, target: 210, isCurrent: false), "Target 210°")
        XCTAssertEqual(P.temperatureStatus(current: 230, target: 210, isCurrent: false), "Target 210°")
        XCTAssertFalse(P.isHeating(current: 100, target: 210, isCurrent: false))
        XCTAssertEqual(P.temperatureStatus(current: 24, target: nil, isCurrent: false), "Target not reported")
        XCTAssertEqual(P.temperatureStatus(current: 24, target: 0, isCurrent: false), "Off")
        XCTAssertEqual(P.temperatureStatus(current: 100, target: 210, isCurrent: true), "→ 210° · heating")
        XCTAssertTrue(P.isHeating(current: 100, target: 210, isCurrent: true), "Fresh read-only monitoring still describes its current report")
    }

    func testPendingScalarControlsKeepRequestedValuesSeparateFromReports() throws {
        typealias P = StudioPrintControlPendingValues
        var pending = P()
        let reported: [P.Key: Int] = [.lamp: 0, .filter: 0, .speed: 2, .airMode: 0,
                                     .heater(.nozzle(0)): 0, .heater(.bed): 0, .heater(.chamber): 0]
        let actions: [StudioPrintControlAction] = [.chamberLight(on: true), .coolingFilter(on: true), .speed(.sport),
            .airDuctMode(1), .nozzleTemperature(extruderID: 0, celsius: 210), .bedTemperature(60), .chamberTemperature(45)]
        XCTAssertTrue(pending.requests.isEmpty, "Rendering/appearance creates no requests")
        for action in actions {
            let request = try XCTUnwrap(pending.request(action, reported: reported))
            XCTAssertEqual(pending.displayed(request.key, reported: reported[request.key]), request.value)
            XCTAssertNotEqual(request.value, reported[request.key], "Decoded telemetry stays unchanged")
            XCTAssertNil(pending.request(action, reported: reported), "A repeated pending target cannot resend")
        }
        pending.observe(from: reported, to: reported)
        XCTAssertEqual(pending.requests.count, actions.count, "Unchanged scalar reports cannot snap controls back")
        var changed = reported; changed[.lamp] = 1
        pending.observe(from: reported, to: changed)
        XCTAssertNil(pending.requests[.lamp])
        XCTAssertEqual(pending.requests.count, actions.count - 1, "One field's report cannot confirm any other control")
        XCTAssertEqual(pending.displayed(.speed, reported: 2), 3)
        XCTAssertEqual(reported[.speed], 2)
        pending.reset()
        XCTAssertTrue(pending.requests.isEmpty)
        XCTAssertNil(pending.displayed(.speed, reported: nil), "An unreported speed does not imply Standard")
    }

    func testPendingReversalIgnoresUnchangedScalarAndOldTimeoutOrFailure() throws {
        typealias P = StudioPrintControlPendingValues
        let cases: [(P.Key, StudioPrintControlAction, StudioPrintControlAction, Int, Int)] = [
            (P.Key.lamp, StudioPrintControlAction.chamberLight(on: true), .chamberLight(on: false), 0, 1),
            (.filter, .coolingFilter(on: true), .coolingFilter(on: false), 0, 1),
            (.speed, .speed(.sport), .speed(.standard), 2, 3),
            (.airMode, .airDuctMode(1), .airDuctMode(0), 0, 1)
        ]
        for (key, first, reversal, before, requested) in cases {
            var pending = P()
            let stale: [P.Key: Int] = [key: before]
            let firstRequest = try XCTUnwrap(pending.request(first, reported: stale))
            let reversed = try XCTUnwrap(pending.request(reversal, reported: stale))
            XCTAssertNotEqual(reversed.token, firstRequest.token)
            XCTAssertEqual(pending.displayed(key, reported: before), before)
            var unrelated = stale; unrelated[.heater(.bed)] = 70
            pending.observe(from: stale, to: unrelated)
            XCTAssertEqual(pending.requests[key], reversed, "A reversal matching old telemetry stays pending")
            pending.expire(firstRequest)
            XCTAssertEqual(pending.requests[key], reversed, "A late timeout or failure cannot remove a newer request")
            var firstReport = unrelated; firstReport[key] = requested
            pending.observe(from: unrelated, to: firstReport)
            XCTAssertEqual(pending.requests[key], reversed, "The earlier request's delayed report cannot snap back")
            var finalReport = firstReport; finalReport[key] = before
            pending.observe(from: firstReport, to: finalReport)
            XCTAssertNil(pending.requests[key], "Only a changed matching scalar confirms the reversal")
        }
    }

    /// Explicit noncoalesced reports, independent of the UI fixture's delay
    /// policy: an old matching A and then opposing B must not settle latest A.
    func testPendingABAControlsSurviveOrderedDelayedAndCoalescedReports() throws {
        typealias P = StudioPrintControlPendingValues
        let cases: [(P.Key, StudioPrintControlAction, StudioPrintControlAction, Int, Int)] = [
            (.lamp, .chamberLight(on: true), .chamberLight(on: false), 0, 1),
            (.filter, .coolingFilter(on: true), .coolingFilter(on: false), 0, 1),
            (.speed, .speed(.sport), .speed(.standard), 2, 3),
            (.airMode, .airDuctMode(1), .airDuctMode(0), 0, 1),
            (.heater(.nozzle(0)), .nozzleTemperature(extruderID: 0, celsius: 210), .nozzleTemperature(extruderID: 0, celsius: 0), 0, 210),
            (.heater(.bed), .bedTemperature(60), .bedTemperature(0), 0, 60),
            (.heater(.chamber), .chamberTemperature(45), .chamberTemperature(0), 0, 45)
        ]
        for (key, actionA, actionB, initial, wanted) in cases {
            for sequence in [[wanted, initial, wanted], [initial, wanted, initial, wanted], [wanted]] {
                var pending = P()
                var telemetry: [P.Key: Int] = [key: initial]
                let first = try XCTUnwrap(pending.request(actionA, reported: telemetry))
                let second = try XCTUnwrap(pending.request(actionB, reported: telemetry))
                let latest = try XCTUnwrap(pending.request(actionA, reported: telemetry))
                XCTAssertTrue(latest.hasAmbiguousReport)
                for report in sequence {
                    var incoming = telemetry; incoming[key] = report
                    pending.observe(from: telemetry, to: incoming)
                    telemetry = incoming
                    XCTAssertEqual(pending.requests[key], latest, "Old matching/opposing reports cannot settle the latest A")
                    XCTAssertEqual(pending.displayed(key, reported: report), wanted, "The latest requested value must never snap back")
                    pending.expire(first); pending.expire(second)
                    XCTAssertEqual(pending.requests[key], latest, "Older failures and timeouts cannot discard the latest A")
                }
                XCTAssertNil(pending.request(actionA, reported: telemetry), "No duplicate command is requested")
                pending.expire(latest)
                XCTAssertNil(pending.requests[key], "Latest failure or bounded expiry releases the presentation")
                XCTAssertEqual(pending.displayed(key, reported: telemetry[key]), telemetry[key])
            }
        }
    }

    func testFanABAKeepsLatestTargetThroughExplicitOldReportSequence() throws {
        for sequence in [[6, 8, 6], [8, 6, 8, 6], [6]] {
            var fan = StudioPrintControlFanDraft()
            fan.update(6); XCTAssertEqual(fan.release(reported: 0, enabled: true), 6)
            let first = try XCTUnwrap(fan.pending)
            fan.update(8); XCTAssertEqual(fan.release(reported: 0, enabled: true), 8)
            let second = try XCTUnwrap(fan.pending)
            fan.update(6); XCTAssertEqual(fan.release(reported: 0, enabled: true), 6)
            let latest = try XCTUnwrap(fan.pending)
            XCTAssertTrue(latest.hasAmbiguousReport)
            XCTAssertEqual(latest.timeoutSeconds, 30)
            for report in sequence {
                fan.observe(reported: report)
                XCTAssertEqual(fan.displayed(reported: report), 6)
                XCTAssertEqual(fan.pending, latest, "An earlier A report cannot expose the following stale B")
                fan.expire(first.token); fan.expire(second.token)
                XCTAssertEqual(fan.pending, latest)
            }
            fan.update(6)
            XCTAssertNil(fan.release(reported: 0, enabled: true), "Repeating the latest target never resends")
            fan.expire(latest.token)
            XCTAssertNil(fan.pending)
            XCTAssertEqual(fan.displayed(reported: 0), 0, "Failure/expiry shows actual telemetry")
            XCTAssertNil(fan.release(reported: 0, enabled: true), "Report reconciliation and expiry cannot generate a command")
        }
    }

    func testUniqueReplacementTargetsConfirmNormallyAndFanKeepsFiveSecondTimeout() throws {
        typealias P = StudioPrintControlPendingValues
        var pending = P()
        let reported: [P.Key: Int] = [.speed: 2]
        let first = try XCTUnwrap(pending.request(.speed(.silent), reported: reported))
        let latest = try XCTUnwrap(pending.request(.speed(.sport), reported: reported))
        XCTAssertEqual(latest.supersededValues, [1])
        XCTAssertFalse(latest.hasAmbiguousReport)
        pending.expire(first)
        XCTAssertEqual(pending.requests[.speed], latest)
        pending.observe(from: reported, to: [.speed: 3])
        XCTAssertNil(pending.requests[.speed], "A unique replacement target confirms immediately")

        var fan = StudioPrintControlFanDraft()
        fan.update(6); XCTAssertEqual(fan.release(reported: 0, enabled: true), 6)
        let old = try XCTUnwrap(fan.pending)
        fan.update(8); XCTAssertEqual(fan.release(reported: 0, enabled: true), 8)
        let replacement = try XCTUnwrap(fan.pending)
        XCTAssertEqual(replacement.supersededSteps, [6])
        XCTAssertFalse(replacement.hasAmbiguousReport)
        XCTAssertEqual(replacement.timeoutSeconds, 5, "Ordinary pending fan behavior is unchanged")
        fan.expire(old.token)
        fan.observe(reported: 6)
        XCTAssertEqual(fan.pending, replacement)
        fan.observe(reported: 8)
        XCTAssertNil(fan.pending, "6→8 confirms as soon as the actual report reaches unique 8")
        XCTAssertEqual(fan.displayed(reported: 8), 8)
    }

    func testAmbiguousHistorySurvivesFurtherRequestsButNewUniqueTargetCanConfirm() throws {
        typealias P = StudioPrintControlPendingValues
        var pending = P()
        let reported: [P.Key: Int] = [.speed: 2]
        _ = pending.request(.speed(.silent), reported: reported)
        _ = pending.request(.speed(.sport), reported: reported)
        let repeated = try XCTUnwrap(pending.request(.speed(.silent), reported: reported))
        XCTAssertTrue(repeated.hasAmbiguousReport)
        let unique = try XCTUnwrap(pending.request(.speed(.ludicrous), reported: reported))
        XCTAssertEqual(unique.supersededValues, [1, 3])
        XCTAssertFalse(unique.hasAmbiguousReport)
        pending.observe(from: reported, to: [.speed: 4])
        XCTAssertNil(pending.requests[.speed], "A unique later target is distinguishable from every unresolved predecessor")
    }

    func testCurrentFailureOrTimeoutRollsBackOnlyItsOwnPendingControl() throws {
        typealias P = StudioPrintControlPendingValues
        var pending = P()
        let reported: [P.Key: Int] = [.lamp: 0, .filter: 0]
        let lamp = try XCTUnwrap(pending.request(.chamberLight(on: true), reported: reported))
        let filter = try XCTUnwrap(pending.request(.coolingFilter(on: true), reported: reported))
        pending.expire(lamp)
        XCTAssertEqual(pending.displayed(.lamp, reported: 0), 0, "Failed send restores actual telemetry")
        XCTAssertEqual(pending.requests[.filter], filter)
        pending.expire(filter)
        XCTAssertEqual(pending.displayed(.filter, reported: 0), 0)
        XCTAssertTrue(pending.requests.isEmpty)
    }

    func testPendingSpeedReversalPreservesExistingAvailabilityGates() throws {
        let printing = try state("RUNNING", #""cfg":"200","fun":"0","aux":"0","stat":"0","#)
        XCTAssertTrue(StudioPrintControlRules.gate(.speed(.standard), printing).isDisabled)
        XCTAssertEqual(StudioPrintControlRules.gate(.speed(.standard), printing, replacing: .speed(.sport)), .direct,
                       "Returning to the old report is a real reversal of a pending speed request")
        XCTAssertTrue(StudioPrintControlRules.gate(.speed(.sport), printing, replacing: .speed(.sport)).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.speed(.standard), try idle(), replacing: .speed(.sport)).isDisabled,
                      "Pending presentation cannot enable speed when no print is running")
        let laser = try report(#""gcode_state":"IDLE","device":{"type":16}"#)
        XCTAssertTrue(StudioPrintControlRules.gate(.chamberLight(on: false), laser, replacing: .chamberLight(on: true)).isDisabled)
        XCTAssertTrue(StudioPrintControlRules.gate(.nozzleTemperature(extruderID: 0, celsius: 999), try idle(),
                                                 replacing: .nozzleTemperature(extruderID: 0, celsius: 210)).isDisabled)
        let duct = #""device":{"airduct":{"modeCur":0,"subMode":0,"modeList":[{"modeId":0,"ctrl":[16],"off":[]},{"modeId":1,"ctrl":[16],"off":[]}],"parts":[{"id":16,"func":1,"state":40,"range":6553600}]}}"#
        let idleDuct = try report(#""gcode_state":"IDLE","cfg":"0","fun":"400000000000","aux":"0","stat":"0","# + duct)
        let printingDuct = try report(#""gcode_state":"RUNNING","cfg":"0","fun":"400000000000","aux":"0","stat":"0","# + duct)
        XCTAssertEqual(StudioPrintControlRules.gate(.airDuctMode(0), idleDuct, replacing: .airDuctMode(1)), .direct)
        XCTAssertEqual(StudioPrintControlRules.gate(.airDuctMode(0), printingDuct, replacing: .airDuctMode(1)),
                       .notice(title: "Warning", message: StudioPrintControlRules.modeLockedText),
                       "Reversal cannot bypass the printing mode lock")
        XCTAssertTrue(StudioPrintControlRules.gate(.airDuctMode(2), idleDuct, replacing: .airDuctMode(1)).isDisabled)
    }

    func testUnknownSpeedHasNoSelectedSegmentAndReportedSpeedHasExactlyOne() throws {
        let unreported = try report(#""gcode_state":"RUNNING""#)
        XCTAssertNil(unreported.speedLevel)
        XCTAssertFalse(StudioPrintControlSpeed.allCases.contains {
            StudioPrintControlPresentation.speedSelected($0, reported: unreported.speedLevel)
        })
        for reported in StudioPrintControlSpeed.allCases {
            XCTAssertEqual(StudioPrintControlSpeed.allCases.filter {
                StudioPrintControlPresentation.speedSelected($0, reported: reported)
            }, [reported])
        }
    }

    @MainActor
    func testAmbiguousLampOutcomeCannotHideMissingFinalONAfterOldONAndOFFReports() throws {
        let t = Date(timeIntervalSince1970: 1_000)
        var off = try idle(); off.chamberLightOn = false
        var on = off; on.chamberLightOn = true
        var pending = StudioPrintControlPendingValues()
        let initial = StudioPrintControlPendingValues.reported(off)
        let first = try XCTUnwrap(pending.request(.chamberLight(on: true), reported: initial))
        let second = try XCTUnwrap(pending.request(.chamberLight(on: false), reported: initial))
        let latest = try XCTUnwrap(pending.request(.chamberLight(on: true), reported: initial))
        var outcome = StudioPrintControlOutcome(id: latest.token, action: latest.action,
            phase: .answered(notice: nil, at: t), before: off, hasAmbiguousReport: latest.hasAmbiguousReport)
        // The sender's immediate acknowledgement check and the status view's
        // report observer share this exact reconciliation method.
        outcome.observeReport(on, now: t + 1)
        pending.observe(from: initial, to: StudioPrintControlPendingValues.reported(on))
        XCTAssertNil(outcome.reportedAt, "The old ON cannot confirm the latest ON.")
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome), "No four-second success cleanup may discard this outcome.")
        outcome.observeReport(off, now: t + 2)
        pending.observe(from: StudioPrintControlPendingValues.reported(on), to: initial)
        pending.expire(first); pending.expire(second)
        XCTAssertEqual(pending.requests[.lamp], latest)
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: off, now: t + 29))
        pending.expire(latest) // Local pending presentation expires independently.
        XCTAssertEqual(pending.displayed(.lamp, reported: 0), 0)
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(outcome, report: off, now: t + 31),
                      "Missing final ON must remain visible after pending presentation expires.")
        guard case .notReported? = outcome.reportStatus(off, now: t + 31) else { return XCTFail("Expected the actual missing-report warning") }
        XCTAssertNil(outcome.reportedAt)
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome))
        // A later current ON removes the warning without claiming which ON
        // request caused it, and without generating another request.
        outcome.observeReport(on, now: t + 32)
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: on, now: t + 32))
        XCTAssertNil(outcome.reportedAt)
        XCTAssertTrue(pending.requests.isEmpty)
    }

    @MainActor
    func testAmbiguousFanOutcomeSurvivesOldMatchingReportAndCurrentFailure() throws {
        let t = Date(timeIntervalSince1970: 1_000)
        var before = try idle(); before.fans = [.init(id: 1, step: 0, status: .adjustable)]
        var oldA = before; oldA.fans[0].step = 6
        var oldB = before; oldB.fans[0].step = 8
        var fan = StudioPrintControlFanDraft()
        fan.update(6); _ = fan.release(reported: 0, enabled: true)
        let first = try XCTUnwrap(fan.pending)
        fan.update(8); _ = fan.release(reported: 0, enabled: true)
        fan.update(6); _ = fan.release(reported: 0, enabled: true)
        let latest = try XCTUnwrap(fan.pending)
        var outcome = StudioPrintControlOutcome(id: latest.token, action: .fan(partID: 1, step: latest.step),
            phase: .answered(notice: nil, at: t), before: before, hasAmbiguousReport: latest.hasAmbiguousReport)
        outcome.observeReport(oldA, now: t + 1); fan.observe(reported: 6)
        outcome.observeReport(oldB, now: t + 2); fan.observe(reported: 8)
        fan.expire(first.token)
        XCTAssertEqual(fan.pending, latest)
        XCTAssertNil(outcome.reportedAt)
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome))
        fan.expire(latest.token)
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(outcome, report: oldB, now: t + 31))
        XCTAssertEqual(fan.displayed(reported: 8), 8)
        outcome.phase = .failed("Connection lost")
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(outcome, report: oldA, now: t + 32),
                      "Matching telemetry must never suppress a real command failure.")
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome))
    }

    @MainActor
    func testAmbiguousCurrentTargetsStayQuietAtTimeoutForEveryScalarControl() throws {
        let t = Date(timeIntervalSince1970: 1_000)
        let actions: [StudioPrintControlAction] = [.chamberLight(on: true), .coolingFilter(on: true),
            .speed(.sport), .airDuctMode(1), .fan(partID: 1, step: 6),
            .nozzleTemperature(extruderID: 0, celsius: 210), .bedTemperature(60), .chamberTemperature(45)]
        for action in actions {
            var different = try idle()
            different.chamberLightOn = false; different.speedLevel = .standard
            different.airDuct = .init(currentMode: 0, subMode: 0, modes: [], parts: [])
            different.fans = [.init(id: 1, step: 0, status: .adjustable)]
            different.nozzles[0]?.target = 0; different.bedTarget = 0; different.chamberTarget = 0
            var matching = different
            switch action {
            case .chamberLight: matching.chamberLightOn = true
            case .coolingFilter: matching.airDuct?.subMode = 1
            case .speed: matching.speedLevel = .sport
            case .airDuctMode: matching.airDuct?.currentMode = 1
            case .fan: matching.fans[0].step = 6
            case .nozzleTemperature: matching.nozzles[0]?.target = 210
            case .bedTemperature: matching.bedTarget = 60
            case .chamberTemperature: matching.chamberTarget = 45
            default: XCTFail("Unexpected test action")
            }
            // The old matching report may already be the baseline at send time.
            var outcome = StudioPrintControlOutcome(id: UUID(), action: action, phase: .answered(notice: nil, at: t),
                before: matching, hasAmbiguousReport: true)
            outcome.observeReport(matching, now: t + 1)
            XCTAssertNil(outcome.reportedAt)
            XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: matching, now: t + 31),
                           "A current matching target is not a failure: \(action)")
            XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome), "An ambiguous match is not attributable success")
            XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(outcome, report: different, now: t + 31),
                          "An old matching baseline must not silence the current missing target: \(action)")
            outcome.phase = .answered(notice: "Printer warning", at: t)
            XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(outcome, report: matching, now: t + 31))
        }
    }

    @MainActor
    func testAmbiguousTargetMatchingAtDeadlineResolvesQuietlyWithoutAttributingOldReport() throws {
        let t = Date(timeIntervalSince1970: 1_000)
        var off = try idle(); off.chamberLightOn = false
        var on = off; on.chamberLightOn = true
        var outcome = StudioPrintControlOutcome(id: UUID(), action: .chamberLight(on: true),
            phase: .answered(notice: nil, at: t), before: off, hasAmbiguousReport: true)
        outcome.observeReport(on, now: t + 1)
        XCTAssertNil(outcome.currentTargetObservedAt)
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome))
        outcome.observeReport(on, now: t + 31)
        XCTAssertNil(outcome.reportedAt, "Do not attribute an ambiguous match to command completion.")
        XCTAssertEqual(outcome.currentTargetObservedAt, t + 31)
        XCTAssertTrue(StudioPrintControlStatusView.clearsItself(outcome), "The current target can end the watch silently.")
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: on, now: t + 31))
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: off, now: t + 33),
                       "A subsequent external change during cleanup must not invent a missing-report failure.")
        outcome.phase = .failed("Printer refused the command")
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(outcome, report: on, now: t + 34))
        XCTAssertFalse(StudioPrintControlStatusView.clearsItself(outcome))
    }

    @MainActor
    func testUniqueOutcomeStillConfirmsAndCleansUpWithoutRoutineFeedback() throws {
        let t = Date(timeIntervalSince1970: 1_000)
        var before = try idle(); before.bedTarget = 0
        var matching = before; matching.bedTarget = 60
        var outcome = StudioPrintControlOutcome(id: UUID(), action: .bedTemperature(60),
            phase: .answered(notice: nil, at: t), before: before)
        outcome.observeReport(matching, now: t + 1)
        XCTAssertEqual(outcome.reportedAt, t + 1)
        XCTAssertTrue(StudioPrintControlStatusView.clearsItself(outcome))
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: matching, now: t + 31))
    }

    @MainActor
    func testRoutineControlFeedbackIsSilentButFailuresAndMissingReportsRemainVisible() throws {
        let t = Date(timeIntervalSince1970: 1_000)
        let before = try idle()
        let quietActions: [StudioPrintControlAction] = [.jog(.x, millimetres: 10),
            .extrude(extruderID: 0, millimetres: 10), .fan(partID: 1, step: 6), .bedTemperature(60)]
        for action in quietActions {
            var outcome = StudioPrintControlOutcome(id: UUID(), action: action, phase: .sending, before: before)
            XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: before, now: t))
            outcome.phase = .answered(notice: nil, at: t)
            XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(outcome, report: before, now: t))
        }
        let movement = StudioPrintControlOutcome(id: UUID(), action: .jog(.x, millimetres: 10),
            phase: .answered(notice: nil, at: t), before: before)
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(movement, report: before, now: t + 60),
                       "Unknown final coordinates do not become a routine confirmation banner")
        var heater = StudioPrintControlOutcome(id: UUID(), action: .bedTemperature(60),
            phase: .answered(notice: nil, at: t), before: before)
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(heater, report: before, now: t + 31),
                      "An expected target that never arrives still needs attention")
        let reached = try report(#""gcode_state":"IDLE","bed_temper":24,"bed_target_temper":60"#)
        XCTAssertFalse(StudioPrintControlStatusView.requiresAttention(heater, report: reached, now: t + 31))
        heater.phase = .failed("Connection lost")
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(heater, report: before, now: t))
        heater.phase = .answered(notice: "The printer refused this target", at: t)
        XCTAssertTrue(StudioPrintControlStatusView.requiresAttention(heater, report: before, now: t))
    }

    func testFanDragOnlyProducesOneChangedStepOnRelease() {
        var draft = StudioPrintControlFanDraft()
        draft.update(2); draft.update(4); draft.update(7)
        XCTAssertEqual(draft.step, 7, "Dragging changes a local draft only")
        XCTAssertEqual(draft.release(reported: 3, enabled: true), 7)
        XCTAssertNil(draft.release(reported: 3, enabled: true), "A second release cannot repeat the command")
        draft.observe(reported: 7)
        draft.update(7)
        XCTAssertNil(draft.release(reported: 7, enabled: true), "An unchanged value sends nothing after confirmation")
        draft.update(7)
        XCTAssertNil(draft.release(reported: 3, enabled: false), "A gate becoming blocked during the drag cancels it")
        XCTAssertNil(draft.step)
        draft.update(10); draft.cancel()
        XCTAssertNil(draft.release(reported: 3, enabled: true), "Leaving the tab discards an unsent draft")
        draft.update(20)
        XCTAssertEqual(draft.release(reported: 0, enabled: true), 10)
        draft.update(-2)
        XCTAssertEqual(draft.release(reported: 10, enabled: true), 0)
    }

    func testFanReversalToReportedValueReplacesPendingAndSendsOnce() throws {
        let staleReport = try idle()
        let reported = try XCTUnwrap(staleReport.fans.first { $0.id == 1 }).step
        XCTAssertEqual(reported, 0)
        var draft = StudioPrintControlFanDraft()
        draft.update(6)
        let first = try XCTUnwrap(draft.release(reported: reported, enabled: true))
        let oldToken = try XCTUnwrap(draft.pending?.token)

        // No intervening telemetry: the owner changes their mind before 60% is reported.
        draft.update(0)
        let reversal = try XCTUnwrap(draft.release(reported: reported, enabled: true))
        XCTAssertEqual([first, reversal], [6, 0])
        let pending = try XCTUnwrap(draft.pending)
        XCTAssertEqual(pending.step, 0)
        XCTAssertNotEqual(pending.token, oldToken)
        XCTAssertEqual(draft.displayed(reported: reported), 0)
        let action = StudioPrintControlAction.fan(partID: 1, step: reversal)
        XCTAssertEqual(StudioPrintControlRules.gate(action, staleReport), .direct,
                       "Both downstream checks must allow the reversal against stale telemetry")
        XCTAssertEqual(try only(StudioPrintControlCommand.messages(for: action, staleReport))["param"] as? String,
                       "M106 P1 S0 \n")

        XCTAssertNil(draft.release(reported: reported, enabled: true), "A second release cannot resend")
        draft.update(0)
        XCTAssertNil(draft.release(reported: reported, enabled: true), "Repeating the pending target cannot resend")
        draft.observe(reported: reported)
        XCTAssertEqual(draft.pending, pending, "An unchanged scalar must not confirm a reversal to the initial report")
        draft.expire(oldToken)
        XCTAssertEqual(draft.pending, pending, "The old timeout must not clear the reversal")
        draft.observe(reported: 6)
        XCTAssertEqual(draft.pending, pending, "The earlier request's late report must not confirm the reversal")
        draft.observe(reported: 0)
        XCTAssertNil(draft.pending)
        XCTAssertNil(draft.release(reported: 0, enabled: true), "Confirmation cannot resend")
    }

    func testFanPendingSurvivesStaleReportsAndClearsOnlyOnMatch() throws {
        var draft = StudioPrintControlFanDraft()
        draft.update(6)
        XCTAssertEqual(draft.release(reported: 3, enabled: true), 6)
        let pending = try XCTUnwrap(draft.pending)
        XCTAssertNil(draft.step)
        XCTAssertEqual(draft.displayed(reported: 3), 6)
        draft.observe(reported: 3)
        draft.observe(reported: 4)
        XCTAssertEqual(draft.pending, pending, "A stale or different report does not confirm the request")
        XCTAssertEqual(draft.displayed(reported: 4), 6)
        draft.observe(reported: 6)
        XCTAssertNil(draft.pending)
        XCTAssertEqual(draft.displayed(reported: 6), 6)
        XCTAssertNil(draft.release(reported: 6, enabled: true), "A report never generates a command")
    }

    func testFanPendingTimeoutDoesNotClearNewRequestOrActiveDraft() throws {
        var draft = StudioPrintControlFanDraft()
        draft.update(6)
        XCTAssertEqual(draft.release(reported: 3, enabled: true), 6)
        let oldToken = try XCTUnwrap(draft.pending?.token)
        draft.update(8)
        XCTAssertEqual(draft.release(reported: 3, enabled: true), 8)
        let newToken = try XCTUnwrap(draft.pending?.token)
        XCTAssertNotEqual(newToken, oldToken)
        draft.expire(oldToken)
        XCTAssertEqual(draft.pending?.step, 8, "An earlier timeout cannot discard a newer request")
        draft.update(9)
        draft.expire(newToken)
        XCTAssertNil(draft.pending)
        XCTAssertEqual(draft.step, 9, "Timeout only expires the request, not an active drag")
        XCTAssertEqual(draft.displayed(reported: 3), 9)
        draft.cancel()
        XCTAssertEqual(draft.displayed(reported: 4), 4, "After timeout the latest actual report is shown")
        XCTAssertNil(draft.release(reported: 4, enabled: true))
    }

    func testFanNewDragCancellationDisabledReleaseAndResetPreserveSafety() throws {
        var draft = StudioPrintControlFanDraft()
        draft.update(6)
        XCTAssertEqual(draft.release(reported: 3, enabled: true), 6)
        let token = try XCTUnwrap(draft.pending?.token)
        draft.update(8)
        XCTAssertEqual(draft.displayed(reported: 3), 8)
        draft.cancel()
        XCTAssertEqual(draft.displayed(reported: 3), 6, "Cancelling a new drag restores the pending request")
        draft.update(9)
        XCTAssertNil(draft.release(reported: 3, enabled: false))
        XCTAssertNil(draft.step)
        XCTAssertEqual(draft.pending?.token, token, "Busy disables the drag without losing the sent request")
        draft.update(8)
        draft.observe(reported: 6)
        XCTAssertNil(draft.pending)
        XCTAssertEqual(draft.step, 8, "A matching report does not discard a newer drag")
        XCTAssertEqual(draft.release(reported: 6, enabled: true), 8)
        draft.update(9)
        draft.reset()
        XCTAssertNil(draft.pending)
        XCTAssertNil(draft.step)
        XCTAssertEqual(draft.displayed(reported: 6), 6)
        XCTAssertNil(draft.release(reported: 6, enabled: true), "Disappearance cannot send a draft")
        draft.expire(token)
        XCTAssertNil(draft.pending)
    }

    func testFanRepeatedPendingTargetDoesNotResend() throws {
        var draft = StudioPrintControlFanDraft()
        draft.update(6)
        XCTAssertEqual(draft.release(reported: 3, enabled: true), 6)
        let pending = try XCTUnwrap(draft.pending)
        XCTAssertNil(draft.release(reported: 3, enabled: true))
        draft.update(6)
        XCTAssertNil(draft.release(reported: 3, enabled: true), "A second completed gesture at the pending value must not resend")
        XCTAssertEqual(draft.pending, pending)
        XCTAssertNil(draft.step)
        draft.observe(reported: 6)
        draft.update(6)
        XCTAssertNil(draft.release(reported: 6, enabled: true))
        XCTAssertNil(draft.pending)
    }

}


extension StudioPrintControlsTests {
    func testA2LUsesI3ControlsAndNeverExceedsOfficialBedLimit() throws {
        for mqtt in [false, true] {
            let flags = mqtt ? #""cfg":"0","fun":"c000000000","aux":"0","stat":"0","# : ""
            for (range, maximum) in [("", 80), (#", "bed_temp_range":[0,120]"#, 80), (#", "bed_temp_range":[0,60]"#, 60)] {
                let value = try report(flags + #""gcode_state":"IDLE","home_flag":7,"bed_temper":25"# + range,
                                       model: "N9", newProtocol: mqtt)
                XCTAssertFalse(value.limits.isCoreXY, "N9 is the A2L I3 architecture")
                XCTAssertEqual(value.limits.bed.upperBound, maximum)
                XCTAssertNil(value.limits.validate(.bed, 0), "Off remains allowed")
                XCTAssertNil(value.limits.validate(.bed, maximum))
                XCTAssertNotNil(value.limits.validate(.bed, maximum + 1))
                XCTAssertEqual(StudioPrintControlAction.jog(.z, millimetres: -1).prompt(value).title, "Move Z up 1 mm?")
                XCTAssertEqual(StudioPrintControlAction.jog(.z, millimetres: 1).prompt(value).title, "Move Z down 1 mm?")
            }
        }
        for absentCode in [nil, ""] as [String?] {
            var value = try snapshot(#""gcode_state":"IDLE","bed_temper":25"#, model: "N9")
            value.printerModel = absentCode; value.productName = "Bambu Lab A2L"
            let limits = StudioPrintControlLimits.forPrinter(value)
            XCTAssertFalse(limits.isCoreXY)
            XCTAssertEqual(limits.bed.upperBound, 80)
        }
        var unknown = try snapshot(#""gcode_state":"IDLE","bed_temper":25"#, model: "FUTURE")
        let originalUnknownLimits = StudioPrintControlLimits.forPrinter(unknown)
        unknown.productName = "Bambu Lab A2L"
        XCTAssertEqual(StudioPrintControlLimits.forPrinter(unknown), originalUnknownLimits,
                       "A conflicting product name must not reinterpret an unknown model code")
    }

    func testA2LActualCodecUsesI3DirectionsForBothProtocolsAndKeepsX() throws {
        for mqtt in [false, true] {
            let flags = mqtt ? #""cfg":"0","fun":"c000000000","aux":"0","stat":"0","# : ""
            let value = try report(flags + #""gcode_state":"IDLE","home_flag":7"#, model: "N9", newProtocol: mqtt)
            for axis in [StudioPrintControlAxis.x, .y, .z] {
                for request in [-1, 1] {
                    let sent = try only(StudioPrintControlCommand.messages(for: .jog(axis, millimetres: request), value))
                    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: [
                        "model": "N9", "mqtt": mqtt, "axis": axis.rawValue,
                        "requested_mm": request, "actual_command": sent], options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
                    attachment.name = "A2L-actual-codec-\(mqtt ? "mqtt" : "gcode")-\(axis.rawValue)-\(request)"
                    attachment.lifetime = .keepAlways; add(attachment)
                    let expected = axis == .x ? request : -request
                    if mqtt {
                        XCTAssertEqual(sent["command"] as? String, "xyz_ctrl")
                        XCTAssertEqual(sent["axis"] as? String, axis.rawValue)
                        XCTAssertEqual(sent["dir"] as? Int, expected)
                        XCTAssertEqual(sent["mode"] as? Int, 0)
                    } else {
                        XCTAssertEqual(sent["command"] as? String, "gcode_line")
                        let line = "M211 S \nM211 X1 Y1 Z1\nM1002 push_ref_mode\nG91 \nG1 " + axis.rawValue
                            + String(format: "%0.1f", Double(expected)) + " F\(axis == .z ? 900 : 3000)\nM1002 pop_ref_mode\nM211 R\n"
                        XCTAssertEqual(sent["param"] as? String, line)
                    }
                }
            }
        }
    }
}


extension StudioPrintControlsTests {
    func testKnownFleetBedLimitsClampReportsAndPreserveOff() throws {
        for (model, maximum) in [("N1", 80), ("N2S", 100), ("N9", 80), ("C11", 100), ("C12", 100), ("C13", 110), ("BL-P001", 110), ("BL-P002", 110), ("N7", 110)] {
            for (extra, expected) in [("", maximum), (#", "bed_temp_range":[0,120]"#, maximum), (#", "bed_temperature_limit":60"#, 60), (#", "bed_temp_range":[0,120], "bed_temperature_limit":60"#, 60)] {
                let value = try snapshot(#""gcode_state":"IDLE","bed_temper":25"# + extra, model: model)
                let limits = StudioPrintControlLimits.forPrinter(value)
                XCTAssertEqual(limits.bed.upperBound, expected, model)
                XCTAssertNil(limits.validate(.bed, 0), model)
                XCTAssertNil(limits.validate(.bed, expected), model)
                XCTAssertNotNil(limits.validate(.bed, expected + 1), model)
            }
        }
        for (product, maximum) in [("Bambu Lab A1 mini", 80), ("Bambu Lab A1", 100), ("Bambu Lab A2L", 80), ("Bambu Lab P1P", 100), ("Bambu Lab P1S", 100), ("Bambu Lab X1E", 110), ("Bambu Lab X1 Carbon", 110), ("Bambu Lab X1", 110), ("Bambu Lab P2S", 110)] {
            for absent in [nil, ""] as [String?] {
                var value = try snapshot(#""gcode_state":"IDLE","bed_temper":25"#, model: "N1")
                value.printerModel = absent; value.productName = product
                XCTAssertEqual(StudioPrintControlLimits.forPrinter(value).bed.upperBound, maximum, product)
            }
        }
        let restricted = try snapshot(#""gcode_state":"IDLE","bed_temperature_limit":10"#, model: "N1")
        let offOnly = StudioPrintControlLimits.forPrinter(restricted)
        XCTAssertNil(offOnly.validate(.bed, 0))
        XCTAssertNotNil(offOnly.validate(.bed, 20), "A reported cap below the normal UI minimum cannot authorize 20°C")
    }
}

extension StudioPrintControlsTests {
    func testEveryAdmittedModelAliasHasItsOfficialBedMaximum() throws {
        for (model, maximum) in [("BL-P001", 110), ("BL-P002", 110), ("C11", 100), ("C12", 100), ("C13", 110), ("N1", 80), ("N2S", 100), ("N6", 120), ("N6-V2", 120), ("N7", 110), ("N7-V2", 110), ("N9", 80), ("O1C2", 120), ("O1C2-V2", 120), ("O1D", 120), ("O1D-V2", 120), ("O1E", 120), ("O1E-V2", 120), ("O1S", 120), ("O1S-V2", 120), ("O1C", 120)] {
            let value = try snapshot(#""gcode_state":"IDLE","bed_temper":25"#, model: model)
            let limits = StudioPrintControlLimits.forPrinter(value)
            XCTAssertEqual(limits.bed.upperBound, maximum, model)
            XCTAssertNil(limits.validate(.bed, 0), model)
            XCTAssertNil(limits.validate(.bed, maximum), model)
            XCTAssertNotNil(limits.validate(.bed, maximum + 1), model)
        }
    }
}


extension StudioPrintControlsTests {
    func testKnownFleetNozzleLimitsClampReportsAndPreserveOff() throws {
        for (model, maximum) in [("BL-P001", 300), ("BL-P002", 300), ("C11", 300), ("C12", 300), ("C13", 320), ("N1", 300), ("N2S", 300), ("N6", 300), ("N6-V2", 300), ("N7", 300), ("N7-V2", 300), ("N9", 300), ("O1C2", 350), ("O1C2-V2", 350), ("O1D", 350), ("O1D-V2", 350), ("O1E", 350), ("O1E-V2", 350), ("O1S", 350), ("O1S-V2", 350), ("O1C", 350)] {
            for (extra, expected) in [("", maximum), (#", "nozzle_temp_range":[0,400]"#, maximum), (#", "nozzle_temp_range":[0,60]"#, 60)] {
                let value = try snapshot(#""gcode_state":"IDLE","nozzle_temper":25"# + extra, model: model)
                let limits = StudioPrintControlLimits.forPrinter(value)
                XCTAssertEqual(limits.nozzle.upperBound, expected, model)
                XCTAssertNil(limits.validate(.nozzle(0), 0), model)
                XCTAssertNil(limits.validate(.nozzle(0), expected), model)
                XCTAssertNotNil(limits.validate(.nozzle(0), expected + 1), model)
            }
            let restricted = try snapshot(#""gcode_state":"IDLE","nozzle_temp_range":[20,10]"#, model: model)
            // Malformed inverted ranges do not qualify as reported capabilities.
            XCTAssertEqual(StudioPrintControlLimits.forPrinter(restricted).nozzle.upperBound, maximum, model)
            let offOnly = try snapshot(#""gcode_state":"IDLE","nozzle_temp_range":[0,10]"#, model: model)
            XCTAssertNil(StudioPrintControlLimits.forPrinter(offOnly).validate(.nozzle(0), 0))
            XCTAssertNotNil(StudioPrintControlLimits.forPrinter(offOnly).validate(.nozzle(0), 11))
        }
        for (product, maximum) in [("Bambu Lab X1 Carbon", 300), ("Bambu Lab X1", 300), ("Bambu Lab P1P", 300), ("Bambu Lab P1S", 300), ("Bambu Lab X1E", 320), ("Bambu Lab A1 mini", 300), ("Bambu Lab A1", 300), ("Bambu Lab X2D", 300), ("Bambu Lab P2S", 300), ("Bambu Lab A2L", 300), ("Bambu Lab H2C", 350), ("Bambu Lab H2D", 350), ("Bambu Lab H2D Pro", 350), ("Bambu Lab H2S", 350)] {
            for absent in [nil, ""] as [String?] {
                var value = try snapshot(#""gcode_state":"IDLE""#, model: "N1")
                value.printerModel = absent; value.productName = product
                XCTAssertEqual(StudioPrintControlLimits.forPrinter(value).nozzle.upperBound, maximum, product)
            }
        }
        var unknown = try snapshot(#""gcode_state":"IDLE""#, model: "FUTURE")
        unknown.productName = "Bambu Lab H2S"
        XCTAssertEqual(StudioPrintControlLimits.forPrinter(unknown).nozzle.upperBound, 300, "A conflicting explicit unknown code cannot borrow OTA-only fallback")
    }
}

extension StudioPrintControlsTests {
    func testH2CBedLimitHonorsReportedLowerCaps() throws {
        for model in ["O1C", "O1C2", "O1C2-V2"] {
            for (extra, expected) in [("", 120), (#", "bed_temp_range":[0,180]"#, 120), (#", "bed_temp_range":[0,60]"#, 60), (#", "bed_temperature_limit":50"#, 50), (#", "bed_temp_range":[0,60], "bed_temperature_limit":50"#, 50), (#", "bed_temp_range":[0,10]"#, 0)] {
                let limits = StudioPrintControlLimits.forPrinter(try snapshot(#""gcode_state":"IDLE""# + extra, model: model))
                XCTAssertEqual(limits.bed.upperBound, expected, model)
                XCTAssertNil(limits.validate(.bed, 0), model)
                if expected > 0 { XCTAssertNil(limits.validate(.bed, expected), model) }
                XCTAssertNotNil(limits.validate(.bed, max(20, expected + 1)), model)
            }
        }
    }
}
