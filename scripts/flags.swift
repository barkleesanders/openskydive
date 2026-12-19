import CoreGraphics
// Prints the HID-system modifier flags (shift = 0x20000) — "is a modifier stuck?"
print(String(CGEventSource.flagsState(.hidSystemState).rawValue, radix: 16))
