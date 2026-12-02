# Demo recording for the README, driven by VHS (github.com/charmbracelet/vhs).
#
#   brew install vhs
#   cd demo && ./make-fixture.sh && vhs demo.tape
#
# Run it from this directory. `Output` below is resolved against the working
# directory, not against the tape, so recording from anywhere else drops the
# GIF outside the repository — which is exactly how the committed one drifted
# out of date without anybody noticing.
#
# The tape is committed rather than only the GIF so the demo can be
# regenerated when the output changes, instead of quietly drifting out of date
# the way a hand-recorded one does.
#
# Every frame reads a fixture sized to fit one screen. Piping to `head` would
# be the obvious way to bound the output, but it also takes stdout away from
# the terminal, and zlrd then correctly drops colour and JSON expansion — the
# two things the recording exists to show.

Output ../.github/demo.gif
Output ../.github/demo.mp4

Set FontSize 17
Set Width 1200
Set Height 760
Set Padding 24
Set Framerate 24
Set Theme "Builtin Dark"
Set TypingSpeed 35ms

Hide
Type "clear"
Enter
Show

# ── 1. What a mixed-format log looks like with no help ────────────────────
Type "cat sample.log"
Enter
Sleep 2.5s

Type "clear"
Enter
Sleep 300ms

# ── 2. Instant clarity: JSON hierarchy, logfmt colours, expanded payload ──
Type "zlrd sample.log"
Enter
Sleep 4s

Type "clear"
Enter
Sleep 300ms

# ── 3. Search across raw lines and inside expanded nested JSON ────────────
Type 'zlrd -s "charge" sample.log'
Enter
Sleep 4s

Type "clear"
Enter
Sleep 300ms

# ── 4. Level filter across JSON, [ERROR], and logfmt in one command ───────
Type "zlrd -l error sample.log"
Enter
Sleep 3.5s

Type "clear"
Enter
Sleep 300ms

# ── 5. Ten thousand noisy lines collapsed into six root causes ────────────
Type "zlrd -a -m normalized repeat.log"
Enter
Sleep 4.5s
