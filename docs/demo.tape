# docs/demo.tape — regenerate the README demo GIF with VHS.
#   https://github.com/charmbracelet/vhs   ->   vhs docs/demo.tape   (from repo root)
#
# Prereqs: ttyd + ffmpeg + vhs (all installed).
#
# Drives the throwaway project in docs/demo/ (one VM, "web"). Provision it ONCE
# before recording so `up` is a clean boot, not a first-boot key-install:
#     ( cd docs/demo && dfvm up --vm web && dfvm down )
#
# Pacing: the ONLY slow steps are the two VM boots and the shutdown. Each runs
# inside `Hide … Show`, so its wait is executed but NOT recorded — the GIF jumps
# straight to the finished output, with no dead time and no fragile output-
# matching. The Hide Sleeps are generous on purpose (unrecorded time is free);
# bump them if your machine boots slower than ~40s.

Output docs/demo.gif

Set Shell bash
Set FontSize 20
Set Width 1100
Set Height 640
Set Padding 20
Set Theme "Dracula"
Set TypingSpeed 55ms

# Open in the demo project on a clean screen (setup, not recorded).
Hide
Type "cd docs/demo && clear" Enter
Show

Sleep 800ms
Type "dfvm list" Enter
Sleep 2500ms

# 1) Boot a fresh DragonFlyBSD VM (the ~40s boot runs off-camera).
Type "dfvm up --vm web" Enter
Sleep 1200ms
Hide
Sleep 70s
Show
Sleep 1500ms

# 2) It's a real box — write some state into the clone.
Type "dfvm ssh 'echo hello-from-me > /root/DIRTY.txt; cat /root/DIRTY.txt'" Enter
Sleep 4s

# 3) Revert the clone to its pristine provisioned snapshot.
Type "dfvm restore" Enter
Sleep 5s

# 4) Boot the reverted clone (off-camera again).
Type "dfvm up --vm web" Enter
Sleep 1200ms
Hide
Sleep 70s
Show
Sleep 1500ms

# 5) The change is gone — restore rolled the disk back to the snapshot.
Type "dfvm ssh 'cat /root/DIRTY.txt'" Enter
Sleep 4s

Type "dfvm status" Enter
Sleep 2500ms

# 6) Stop the VM (shutdown off-camera).
Type "dfvm down" Enter
Sleep 800ms
Hide
Sleep 20s
Show
Sleep 2500ms
