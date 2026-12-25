import Foundation

var first = Trial()
precondition(first.result == "No audio frames")
first.askedPermission = true
precondition(first.path == "Permission prompt")
first.usedPicker = true
first.received(peak: 0.0, at: first.start + 0.25)
precondition(first.result == "Silent audio · Device picker · 250 ms")
first.received(peak: 0.1, at: first.start + 1)
first.received(peak: 0, at: first.start + 2)
precondition(first.result == "Sound received · Device picker · 250 ms")

var repeatClick = Trial()
precondition(repeatClick.result == "No audio frames")
repeatClick.received(peak: 0.02, at: repeatClick.start + 0.125)
precondition(repeatClick.result == "Sound received · Direct · 125 ms")
print("Passed permission, picker, silence, first audio timing and direct repeat checks.")
