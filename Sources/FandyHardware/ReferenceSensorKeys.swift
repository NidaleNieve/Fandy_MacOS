// Sensor-key definitions adapted from exelban/stats, MIT.
// Copyright (c) 2019 Serhiy Mytrovtsiy. Full notice: docs/licenses/stats.txt.
// Pinned revision 9ceb6e3b20001c4102f473c5dc3e96b388a77da9, Modules/Sensors/values.swift.
// Published sensor regions; physical membership varies by model.
enum ReferenceSensorKeys {
    static let m1Efficiency = ["Tp09", "Tp0T"]
    static let m1Performance = ["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"]
    static let m1Gpu = ["Tg05", "Tg0D", "Tg0L", "Tg0T"]
    static let m2Efficiency = ["Tp1h", "Tp1t", "Tp1p", "Tp1l"]
    static let m2Performance = ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"]
    static let m2Gpu = ["Tg0f", "Tg0j"]
    static let m3Efficiency = ["Te05", "Te0L", "Te0P", "Te0S"]
    static let m3Performance = ["Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E", "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"]
    static let m3Gpu = ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"]
    // One probe per performance group and GPU pair observed in iSMC's M3 Pro captures.
    // https://github.com/dkorunic/iSMC/blob/28a7cf18a32911de041bd14f97f0734417fa22eb/src/temp.txt
    // The M3 Pro index uses Te05/Te0H/Te0S. Te0P remains readable when its paired probe parks.
    static let m3ProEfficiency = ["Te05", "Te0H", "Te0P", "Te0S"]
    static let m3ProPerformance = ["Tp05", "Tp0D", "Tp0L", "Tp0S", "Tp0V", "Tp0b", "Tp0h", "Tp0n", "Tp17", "Tp1F", "Tp1J", "Tp1R"]
    static let m3ProGpu = ["Tg05", "Tg0D", "Tg0L", "Tg01", "Tg0V", "Tg0v", "Tg13", "Tg1B", "Tg1l"]
    static let m4Efficiency = ["Te05", "Te0S", "Te09", "Te0H"]
    static let m4Performance = ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"]
    static let m4Gpu = ["Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]
    static let m5Performance = ["Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"]
    static let m5SuperCores = ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K"]
    static let m5Gpu = ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"]
    // Intel T2: per-core keys (absent cores are skipped). TCGC is the integrated GPU; TGDD the
    // discrete AMD die on 15-inch/16-inch models. shortcut: TGDD is unobserved here, verify on a dGPU model.
    static let intelCores = ["TC1C", "TC2C", "TC3C", "TC4C", "TC5C", "TC6C", "TC7C", "TC8C"]
    static let intelGpu = ["TCGC", "TGDD"]
    static let m4BaseGPU = ["Tg0G", "Tg0H"]
    static let m4ProMaxGPU = ["Tg1U", "Tg1k"]
}
