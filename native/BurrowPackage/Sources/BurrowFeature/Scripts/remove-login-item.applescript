-- Removes one app from "Open at Login", the way System Settings' minus button does.
--   osascript remove-login-item.applescript <name> <path>
-- Prints "removed", "gone" (not in the list), "several" (can't tell which), "moved" (the only
-- one with that name is somewhere else, so it may be another app) or "still there".
-- Matched by path. A deleted app has no path here ("missing value"), so it is matched by name.
on run argv
	set wantedName to item 1 of argv
	set wantedPath to item 2 of argv
	set hits to my matches(wantedName, wantedPath)
	if (count of hits) is 0 then
		tell application "System Events" to set names to name of every login item
		if names contains wantedName then return "moved"
		return "gone"
	end if
	if (count of hits) > 1 then return "several"
	tell application "System Events" to delete login item (item 1 of hits)
	delay 0.5
	if (count of my matches(wantedName, wantedPath)) > 0 then return "still there"
	return "removed"
end run

on matches(wantedName, wantedPath)
	set samePath to {}
	set sameName to {}
	tell application "System Events"
		repeat with i from 1 to (count of login items)
			set p to path of login item i
			if p is not missing value and (p is wantedPath or p is (wantedPath & "/")) then set end of samePath to i
			if p is missing value and (name of login item i) is wantedName then set end of sameName to i
		end repeat
	end tell
	if (count of samePath) > 0 then return samePath
	return sameName
end matches
