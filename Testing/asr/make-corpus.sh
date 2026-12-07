#!/bin/bash
# Builds a small, fixed set of spoken clips for comparing transcription before
# and after a change to the speech library. Synthetic voices (macOS `say`), so
# it is repeatable on any Mac and holds no one's real voice. It is a
# regression check, not an accuracy benchmark: real microphones and real
# accents are what the hardware test is for.
#
#   bash Testing/asr/make-corpus.sh            # writes Testing/asr/corpus/*.wav
set -e
OUT="$(cd "$(dirname "$0")" && pwd)/corpus"
rm -rf "$OUT"; mkdir -p "$OUT"

VOICES=(Daniel Samantha Karen)
PHRASES=(
  "Reminder, call the bank Friday at three about the card."
  "To do, send Ana the invoice before the end of the week."
  "Meeting, Ana Tuesday at three, at the studio."
  "Reminder, book the dentist tomorrow morning."
  "To do, order two more spools of grey filament."
  "Meeting, call with the printer supplier next Thursday at half past ten."
  "The hinge needs another half millimetre of clearance or it binds after printing."
  "Can you check whether the backup folder is on the external drive, and if it is not, move it there before the weekend."
  "Thanks, Tuesday at three works for me. I will bring the printed samples."
  "Add a note to the roadmap that the recorder trial starts once the case is printed."
  "Um, so, I think, uh, we should probably move the launch to the first of December."
  "The total came to one thousand two hundred and forty euros, including the twenty three percent tax."
)
i=0
for phrase in "${PHRASES[@]}"; do
  voice="${VOICES[$((i % ${#VOICES[@]}))]}"
  name=$(printf "%02d-%s" "$i" "$voice")
  say -v "$voice" -o "$OUT/$name.wav" --data-format=LEI16@16000 "$phrase" 2>/dev/null \
    || say -o "$OUT/$name.wav" --data-format=LEI16@16000 "$phrase"
  i=$((i + 1))
done

# One long clip (over 30 seconds) so the disk-backed path for long files runs too.
LONG="This is a longer note, recorded while walking. First, the case. The second print came out better than the first, but the lid still sits a little proud on the left side, so the next version moves the clip inward by one millimetre. Second, the screen. I tried the three layouts on the bench and the plain one, with only the time and a single dot for recording, was the only one I could read in sunlight. Third, the mailbox. Uploads worked on the home network every time, and once on the phone's hotspot. I still need to test what happens when the network drops in the middle of a file. Finally, remember to write down how long the battery lasted, because yesterday it was a little over nine hours with about forty short notes."
say -v Daniel -o "$OUT/90-long-Daniel.wav" --data-format=LEI16@16000 "$LONG" 2>/dev/null \
  || say -o "$OUT/90-long-Daniel.wav" --data-format=LEI16@16000 "$LONG"

ls "$OUT" | wc -l | xargs echo "clips written:"
