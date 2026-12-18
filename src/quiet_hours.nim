## Recurring wall-clock windows. ISO weekdays refer to the start of a window.
import std/[json, options, strutils, times]
import config, models

type
  QuietMode* = enum
    qmOff, qmMute, qmPause

const DayLabels* = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

proc validClock(value: string): bool =
  value.len == 5 and value[2] == ':' and
    value[0..1].allCharsInSet(Digits) and value[3..4].allCharsInSet(Digits) and
    value[0..1] <= "23" and value[3..4] <= "59"

proc parseQuietHours*(node: JsonNode): seq[QuietWindow] =
  if node == nil or node.kind != JArray:
    raise newException(ValueError, "Quiet hours must be an array.")
  for item in node:
    if item.kind != JObject or item{"days"}.isNil or item["days"].kind != JArray:
      raise newException(ValueError, "Quiet hours require weekdays.")
    var window = QuietWindow(start: item{"start"}.getStr, finish: item{"finish"}.getStr,
      mode: item{"mode"}.getStr, enabled: item{"enabled"}.getBool(true))
    if item.hasKey("enabled") and item["enabled"].kind != JBool:
      raise newException(ValueError, "Quiet hours enabled must be a boolean.")
    if not validClock(window.start) or not validClock(window.finish) or window.start == window.finish:
      raise newException(ValueError, "Choose different start and end times in HH:mm format.")
    if window.mode notin ["pause", "mute"]:
      raise newException(ValueError, "Quiet hours mode must be pause or mute.")
    for day in item["days"]:
      if day.getInt notin 1..7 or day.getInt in window.days:
        raise newException(ValueError, "Choose distinct weekdays from 1 to 7.")
      window.days.add day.getInt
    if window.days.len == 0:
      raise newException(ValueError, "Select at least one weekday for quiet hours.")
    result.add window

proc quietModeAt*(windows: seq[QuietWindow]; wall: DateTime): QuietMode =
  let clock = wall.format("HH:mm")
  let today = ord(wall.weekday) + 1
  let yesterday = if today == 1: 7 else: today - 1
  for window in windows:
    if not window.enabled: continue
    let matches =
      if window.start < window.finish:
        today in window.days and window.start <= clock and clock < window.finish
      else:
        (today in window.days and clock >= window.start) or
          (yesterday in window.days and clock < window.finish)
    if matches:
      if window.mode == "pause": return qmPause
      result = qmMute

proc quietMode*(windows: seq[QuietWindow]; instant = getTime()): QuietMode =
  if windows.len > 0:
    result = windows.quietModeAt(instant.inZone(activeTimezone().get(local())))
