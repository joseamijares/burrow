-- Removes one app from "Open at Login", the way System Settings' minus button does.
--   osascript remove-login-item.applescript <name> <path>
-- Prints "removed", "gone" (not in the list), "several" (can't tell which) or "still there".
-- Matched by path first. A deleted app has no path here ("missing value") and a moved one has
-- its new path, so without a match by path a name that appears once will do.
on run argv
	set wantedName to item 1 of argv
	set wantedPath to item 2 of argv
	set hits to my matches(wantedName, wantedPath)
	if (count of hits) is 0 then return "gone"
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
			if (name of login item i) is wantedName then set end of sameName to i
		end repeat
	end tell
	if (count of samePath) > 0 then return samePath
	return sameName
end matches
