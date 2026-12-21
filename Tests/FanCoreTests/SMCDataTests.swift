import Testing

@testable import FanCore

@Test func decodesFPE2RPM() {
  let value = SMCValue(key: "F0Ac", type: "fpe2", size: 2, bytes: [0x13, 0x88])
  #expect(value.doubleValue == 1250)
}

@Test func decodesSP78Temperature() {
  let value = SMCValue(key: "TC0P", type: "sp78", size: 2, bytes: [0x37, 0x80])
  #expect(value.doubleValue == 55.5)
}

@Test func encodesFPE2RPM() {
  let shape = SMCValue(key: "F0Tg", type: "fpe2", size: 2, bytes: [0, 0])
  #expect(encodeRPM(2500, asLike: shape) == [0x27, 0x10])
}
