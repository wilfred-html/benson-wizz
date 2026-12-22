#!/bin/zsh
# The English speech recognition pass behind the speech tests. Run from Terminal (not a sandbox:
# `say`, Apple's speech assets and the Neural Engine are system services). It picks up the
# your own recordings in TestData/owner-voice/ when they exist (scripts/record_commands.swift).
#
#     scripts/stt_eval/run_eval.sh            data, build, the three recipes, then the tables
#     scripts/stt_eval/run_eval.sh score      only the tables, from the last run
#     scripts/stt_eval/run_eval.sh fixed      Benson after the fixes, set against a run on the old code
#                                             (copy that run's results/pipeline*.jsonl and apple-speech-*.jsonl
#                                             into results/before/ first)
#     scripts/stt_eval/run_eval.sh openmic    the open mic while something plays, and the words in the bar: the real
#                                             voice loop fed from files at the pace of the clock (about 40 minutes).
#                                             Compared with results/open-mic/before/ when that run exists.
set -e
cd "${0:A:h}/../.."
export BENSON_EVAL_DIR=TestData/stt-eval
R=TestData/stt-eval/results
mkdir -p $R

if [[ "$1" == "fixed" ]]; then
  swift build --build-tests -j 2 -Xswiftc -O
  # The same scenarios as the pipeline run, through this branch's code.
  BENSON_FIXED_OUT=$R/pipeline-fixed.jsonl \
  BENSON_DIAG_SCENARIOS="wake@voices+owner,followup@edacc+owner,reply200@voices+owner" \
  BENSON_DIAG_VOICE_SENTENCES=o,c \
    swift test --skip-build --filter FixedVoicePipelineTests/testFixedPipeline
  # What echo cancellation does to recognition.
  BENSON_ENHANCER_OUT=$R/enhancer.jsonl swift test --skip-build --filter FixedVoicePipelineTests/testEchoCancellationEffectOnRecognition
  python3 scripts/stt_eval/compare_fixed.py
  exit 0
fi

if [[ "$1" == "openmic" ]]; then
  swift build --build-tests -j 2 -Xswiftc -O
  # A home of its own: the real settings and log are never touched, and the voice pack is the one in TestData.
  export CFFIXED_USER_HOME=$(mktemp -d)
  mkdir -p "$CFFIXED_USER_HOME/Library/Application Support/FluidAudio/Models"
  ln -s "$PWD/TestData/models/parakeet-tdt-0.6b-v2" "$CFFIXED_USER_HOME/Library/Application Support/FluidAudio/Models/"
  mkdir -p $R/open-mic/after
  for group in video late reopen followup headphones held wakemusic wakevideo local wake; do
    BENSON_RIG_GROUPS=$group BENSON_RIG_OUT=$R/open-mic/after/$group.jsonl \
      swift test --skip-build -Xswiftc -O --filter OpenMicRigTests
  done
  python3 scripts/stt_eval/open_mic.py $R/open-mic/before $R/open-mic/after --misses
  exit 0
fi

if [[ "$1" != "score" ]]; then
  # System voices for every installed English region, about ten EdAcc clips per accent, the owner.
  python3 scripts/stt_eval/prepare_data.py voices edacc manifest

  # Optimised, so Earlybird runs at the app's speed (two compile jobs: other builds share this Mac).
  swift build --build-tests -j 2 -Xswiftc -O

  # Benson's path stage by stage on the same audio, Parakeet v2 then Ultra (one model loaded at a time).
  # (The quick pass in the speech tests: the first 19 commands per core voice, 5 EdAcc clips per accent,
  # the reply cases on your own recordings. Widen these for a fuller run.)
  BENSON_DIAG_MODEL=both \
  BENSON_DIAG_SOURCES=voices,edacc,owner \
  BENSON_DIAG_SCENARIOS="wake@voices+owner,followup@edacc+owner,reply200@owner,replyfix200@owner" \
  BENSON_DIAG_VOICE_SENTENCES=o0,o1 \
  BENSON_DIAG_EDACC_PER_GROUP=5 \
  BENSON_DIAG_OUT=$R/pipeline.jsonl \
    swift test --skip-build --filter VoicePipelineDiagnosisTests

  # Apple SpeechTranscriber with the speaker's region locale and the screen words as contextual strings.
  BENSON_EVAL_ENGINE=apple-speech BENSON_EVAL_LOCALE=matched BENSON_EVAL_CONTEXT=1 BENSON_EVAL_LANGS=en \
  BENSON_EVAL_SOURCES=voices,edacc,owner BENSON_EVAL_OUT=$R/apple-speech-matched-context.jsonl \
    swift test --skip-build --filter SpeechEngineEvalTests

  # Speed, CPU and memory of each Parakeet model on its own.
  for engine in parakeet-v2 parakeet-ultra; do
    BENSON_EVAL_ENGINE=$engine BENSON_EVAL_LANGS=en BENSON_EVAL_SOURCES=voices,edacc,owner \
    BENSON_EVAL_OUT=$R/$engine.jsonl swift test --skip-build --filter SpeechEngineEvalTests
  done
fi

python3 scripts/stt_eval/score.py
