#!/bin/bash
# AutoMix: the planner's rules, and the scorecard over the owner's real pairs.
#
# The rule cases are Rust tests. The scorecard reads the app's own stream cache
# (read-only, numbered by default) and plans 50 pairs through the same entry the app
# calls, so it measures the planner on real audio rather than on fixtures.
#
# The corpus half runs in --release: the beat and vocal models are ONNX graphs,
# and in a debug profile one three-minute track takes minutes instead of a
# second, which makes the check unusable rather than thorough.
#
# Run: scripts/check-automix.sh            (corpus at the default cache path)
#      AUTOMIX_CORPUS=/path scripts/check-automix.sh
# Set AUTOMIX_SHOW_TITLES=1 for local troubleshooting only.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
cd "$repo/native-core" || exit 2

# Cargo succeeds even when a filter matches no tests. Pass complete paths,
# then require a pass for each one before reporting a successful check.
cases=(
  analyzer::plan::tests::techniques::effect_earned_only_for_a_real_clash
  analyzer::plan::tests::tempo::a_five_percent_gap_keeps_the_analysed_blend
  analyzer::plan::tests::tempo::a_true_beatmatch_still_blends
  analyzer::plan::tests::techniques::mismatched_tempos_get_a_dj_technique_not_a_fade
  analyzer::plan::tests::techniques::a_spent_effect_budget_keeps_the_blend
  analyzer::plan::tests::edges::pair_five_keeps_its_phrase_and_holds_the_final_chord
  analyzer::plan::tests::edges::a_cold_ending_keeps_its_effect_inside_the_decay
  mixer::tests::blends::mix_into_ramps_between_chunk_targets
  mixer::tests::blends::every_style_has_no_hole_at_the_handover
  mixer::tests::blends::a_cold_ending_holds_the_chord_at_unity
  mixer::tests::blends::a_cold_ending_renders_flat_through_its_chord
  mixer::tests::blends::a_transition_match_is_settled_before_the_first_audible_frame
  mixer::tests::blends::a_correlated_dj_blend_does_not_bump_at_the_midpoint
)
result="$(cargo test --locked --lib -- --exact --show-output --test-threads=1 --format=pretty "${cases[@]}" 2>&1)" || {
  printf '%s\n' "$result" | tail -35
  exit 1
}
for name in "${cases[@]}"; do
  if ! grep -Fxq "test $name ... ok" <<< "$result"; then
    echo "FAIL missing Automix test: $name" >&2
    exit 1
  fi
done
echo "ok   ${#cases[@]} planner and rendered transition checks"
grep -E '^(EchoOut|LoopRoll|ReverbWash|DropCut|EqualPower|DjBlend|DjFilter|ColdEnd):|^DjBlend correlated:' <<< "$result" || true

regions="$(cargo test --locked --lib playback_regions::tests:: -- --format=pretty 2>&1)" || {
  printf '%s\n' "$regions" | tail -20
  exit 1
}
if ! grep -Eq '^test result: ok\. [1-9][0-9]* passed; 0 failed; 0 ignored;' <<< "$regions"; then
  echo "FAIL no complete playback region test run" >&2
  exit 1
fi
echo "ok   $(grep -Fc 'test playback_regions::tests::' <<< "$regions") playback region checks"

# The scorecard reads both graphs from native-core/fixtures/models by default.
# Fill it with scripts/fetch-automix-models.sh; the test fails rather than
# silently measuring the DSP fallback when either graph is absent.
corpus="${AUTOMIX_CORPUS:-$HOME/Library/Caches/BitChord/audio}"
if [ ! -d "$corpus" ]; then
  echo "SKIP Automix real-pair checks: no corpus directory"
  exit 0
fi

out="$(AUTOMIX_CORPUS="$corpus" RUST_LOG=native_core=info \
  cargo test --release --locked --lib -- --ignored --exact tests::automix_corpus_scorecard --nocapture --format=pretty 2>&1)" || {
  echo "FAIL Automix real-pair checks. Verify both models and at least 51 regular M4A files." >&2
  # Avoid exposing local paths and metadata from the decoder on a failed run.
  exit 1
}

# Read only the numeric summaries produced by the pinned Rust test. A missing,
# partial or changed result must never silently turn into a zero measurement.
summary="$(grep '^automix scorecard: usable' <<< "$out")"
summary_pattern='^automix scorecard: usable ([0-9]{1,2})/50, median fade ([0-9]+[.][0-9]{2})s, effects ([0-9]{1,2})/50, min fade ([0-9]+[.][0-9]{2})s, min non-DropCut fade ([0-9]+[.][0-9]{2})s, bridged ([0-9]{1,2})/50$'
if ! grep -Fq 'test result: ok. 1 passed; 0 failed; 0 ignored;' <<< "$out" ||
   ! [[ "$summary" =~ $summary_pattern ]]; then
  echo "FAIL missing or invalid 50-pair scorecard" >&2
  exit 1
fi
pairs=50
usable=$((10#${BASH_REMATCH[1]}))
median="${BASH_REMATCH[2]}"
effects=$((10#${BASH_REMATCH[3]}))
minfade="${BASH_REMATCH[4]}"
min_nondropcut="${BASH_REMATCH[5]}"
bridged=$((10#${BASH_REMATCH[6]}))
if (( usable > pairs || effects > pairs || bridged > pairs )); then
  echo "FAIL impossible pair counts" >&2
  exit 1
fi
grep -E '^ *[0-9]+\. |^automix scorecard' <<< "$out"

fail=0
# Enforced: freshness. At most three transitions in four use an effect (the
# owner's pacing, 2026-10-25); the corpus is paced as the app paces it.
if [ "$pairs" -gt 0 ]; then
  if [ $((effects * 100)) -le $((pairs * 75)) ]; then
    echo "ok   effects are within the 75% budget — $effects of $pairs"
  else
    echo "FAIL effects are $effects of $pairs, over the 75% budget"
    fail=1
  fi
fi

# Enforced: E. A final chord is never faded through on a handover that lands on
# the record's ending, and no mix-out discards more than the 12 s cap.
edges_line="$(grep '^automix edges:' <<< "$out")"
edges_pattern='^automix edges: discarded out median [0-9]+[.][0-9]s max ([0-9]+[.][0-9])s, in median [0-9]+[.][0-9]s max ([0-9]+[.][0-9])s, cold endings [0-9]+, clipped final chords ([0-9]+)$'
if ! [[ "$edges_line" =~ $edges_pattern ]]; then
  echo "FAIL missing or invalid edge measurements"
  fail=1
else
  max_out="${BASH_REMATCH[1]}"
  max_in="${BASH_REMATCH[2]}"
  clipped="${BASH_REMATCH[3]}"
  if [ "$clipped" = "0" ]; then
    echo "ok   no final chord is faded through — $edges_line"
  else
    echo "FAIL $clipped final chord(s) are clipped"
    fail=1
  fi
  awk -v m="$max_out" 'BEGIN { if (m + 0 <= 12.0) print "ok   outgoing discarded music stays within 12s — " m "s"; else { print "FAIL outgoing discarded music " m "s is over 12s"; exit 1 } }' || fail=1
  awk -v m="$max_in" 'BEGIN { if (m + 0 <= 12.0) print "ok   incoming discarded music stays within 12s — " m "s"; else { print "FAIL incoming discarded music " m "s is over 12s"; exit 1 } }' || fail=1
  echo "$edges_line" | sed -E 's/^automix edges: /     /'
fi

# Reported: length. These are the owner's bar and are met by the transition
# length work (E), not by this rule set, so they are printed, not enforced yet.
awk -v m="$median" 'BEGIN { if (m + 0 >= 8.0) print "ok   median overlap " m "s is at least a phrase pair (>= 8s)"; else print "target median overlap " m "s is under 8s" }'
awk -v m="$minfade" 'BEGIN { if (m + 0 >= 4.0) print "ok   shortest overlap " m "s is at least 4s (DropCut exempt)"; else print "target shortest overlap " m "s is under 4s" }'

# Enforced (E-2): the owner rejected short overlaps. Every non-DropCut blend is
# at least a 3 s phrase now that a cold ending keeps its phrase instead of
# collapsing to the chord's decay.
awk -v m="$min_nondropcut" 'BEGIN { if (m + 0 >= 3.0) print "ok   shortest non-DropCut overlap " m "s is at least 3s"; else { print "FAIL shortest non-DropCut overlap " m "s is under 3s"; exit 1 } }' || fail=1

# Reported: F. A bridge is an extension of a clean crossfade, so it is not a
# gate of its own; the per-row reason says why a pair did not bridge and the
# median line says whether the length work reached the owner's bar.
echo "     loop bridges: ${bridged:-0} of $pairs (the per-row reason names the blocker)"

exit "$fail"
