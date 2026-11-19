# Transcription regression check

Compares what the speech library hears before and after a change to it. Local
only, like `Testing/smoke/` and `Testing/prompts/`: it loads the speech model.

```bash
bash Testing/asr/make-corpus.sh                       # 13 clips into Testing/asr/corpus (not in git)
echo "my-label" > /tmp/shhhcribble-asr-regression     # the label names the report
xcodebuild -scheme Shhhcribble -configuration Debug -destination 'platform=macOS' \
  test -only-testing:ShhhcribbleTests/AsrRegressionTests
rm /tmp/shhhcribble-asr-regression
diff Testing/asr/transcripts-<before>.txt Testing/asr/transcripts-<after>.txt
```

The test is skipped unless the marker file exists, so the normal test run never
loads the model for it.

## What it is and is not

- The clips are synthetic voices (macOS `say`, three voices), so the check is
  repeatable on any Mac and holds nobody's real voice. Twelve short notes in
  the shape the recorder will send ("Reminder, ...", "To do, ...",
  "Meeting, ...") and one clip over 30 seconds, which takes the path long files
  take.
- It is a regression check, not an accuracy benchmark. Clean synthetic speech
  says nothing about AirPods, a noisy room or a real accent. That is what the
  hardware test is for, and this does not replace it.
- It reports; it does not judge. Read the diff.

## 0.13.6 to 0.18.3 (2026-11-19)

Both reports are in this folder. The twelve short clips came out word for word
the same. The long clip differs in two words, and both moved toward what was
said: "a little crowd" became "a little proud", and "every day" became "every
time".

Worth knowing for the recorder's keyword parser, on both versions: the name
"Ana" was heard as "on of" and "on a", "To-do" comes out as "To do", and
"at three" came out once as "at three" and once as "at 3".
