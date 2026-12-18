# Parsing FHIR once

> Historical results for the revisions below. The current [Lisp reader](../../src/json.lisp) replaces Jansson. New imports preserve the source digits of quantities, so serialized bytes and numeric filter timings can differ.

On the [1,000-patient snapshot](../synthea/1000.json), parsing each FHIR resource once reduced import time from 28.98 to 9.63 seconds. Both builds wrote **identical database bytes**. The highest memory charge to the command's cgroup rose from 220 to 403 MiB. Maximum process RSS fell from 97 to 86 MiB. File cache was uncontrolled.

## Why change the reader

The first build validated every line with Jansson, discarded the result, then rebuilt the whole resource in Lisp with Yason. The optimized reader extracts the needed fields from the validated tree and frees it after each line. Only the ELM path needs a complete Lisp tree. The query plan still does one indexed lookup for system and code.

SBCL 2.2.9 on Ubuntu 24.04 x86-64, CPU 0. The sample contains the first 12,000 Observations from the manifest. The profile covers line reading and projection to /dev/null, excluding sort, snapshot writing and queries. SBCL allocation counts exclude native allocations.

| Reader | First / warm seconds | First / warm Lisp bytes allocated | First / warm GC ms |
| --- | ---: | ---: | ---: |
| 44bebcb | 0.966 / 0.906 | 348,503,072 / 348,572,752 | 30 / 7 |
| 446cd14 | 0.291 / 0.320 | 113,472,912 / 113,456,896 | 15 / 14 |

In a separate instrumented pass, `sb-profile` attributed 0.845 of 0.868 seconds and 267,712,112 bytes to `parse-document`. After the change, `parse-resource` took 0.208 seconds and `import-resource` 0.031 seconds. Disassembly confirmed one call to `JSON-LOADS` in the new reader. GC time did not consistently decrease.

For a fresh build plus import of the sample and all Patients on CPU 2, the times were 2.92 and 1.99 seconds including SBCL compilation. Two further CLI imports took 1.39 and 1.34 seconds on the first build and 0.46 and 0.46 on the second. Every pair passed `cmp`. An earlier CPU 0 run with prebuilt executables gave 1.27, 1.27 and 1.25 seconds against 0.44, 0.44 and 0.43 seconds.

## Full import

One [recorded run](samples.jsonl) per build on 1,000 Patients and 347,693 Observations. The baseline is the original paired comparison. All five ID lists agreed with the independent manifest after reopening the two new databases in fresh processes.

| Build | Snapshot | Wall s | Max RSS KiB | Cgroup peak bytes | Database bytes |
| --- | --- | ---: | ---: | ---: | ---: |
| 44bebcb | v1 | 28.975 | 99,112 | 230,625,280 | 26,005,505 |
| 446cd14 | v1 | 9.631 | 88,352 | 422,932,480 | 26,005,505 |
| caeb4a6 | v2 | 10.872 | 89,444 | 312,750,080 | 60,298,649 |

Only the first two rows isolate the reader change. The clinical projection adds event dates, quantities and counts. A [separate 5,000-patient run](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/d607d58/bench/results/scale.md) found 61.15 seconds for the clinical build versus 162.18 seconds for the baseline. The original paired query measurements still describe the earlier build.

## Reproduce

Run from the repository root with the [synthetic input](../synthea/README.md) prepared. Set `input` to the absolute directory containing Patient.ndjson and Observation.ndjson. Use GNU time and the [benchmark scope function](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/d607d58/bench/README.md#linux-setup) with CPUs 2 and 3, 4 GiB outer limit and swap off. The shell should run as the project user with sudo for the transient unit.

```bash
taskset -c 2 bench/import/sample.sh "$input"
work=$(mktemp -d)
for rev in 44bebcb 446cd14 caeb4a6; do
    mkdir "$work/$rev"
    git archive "$rev" | tar xf - -C "$work/$rev"
    git archive e24b9b8 bench/measure.py | tar xf - -C "$work/$rev"
    sha=$(git rev-parse "$rev")
    (
        cd "$work/$rev"
        ./scripts/build
        scope /usr/bin/python3 bench/measure.py --input "$input" --build "$sha" \
          --threads 1 --memory-mib 3584 --timeout 180 --mode load --stage import \
          --query none --out results/import --database build/study.db --file-cache uncontrolled \
          --result-cache none -- ./cqlbase import build/study.db "$input"
    )
done
cmp "$work/44bebcb/build/study.db" "$work/446cd14/build/study.db"
```

To profile either v1 reader, create `build/sample/Observation.ndjson` with `head -n 12000` and start `sbcl --no-userinit --load src/load.lisp` in its extracted directory. Use `parse-document` for the older build in the disassembly and profiling forms.

```lisp
(in-package :cqlbase)
(defun profile-input ()
  (with-open-file (rows "/dev/null" :direction :output :if-exists :append)
    (read-ndjson "build/sample/Observation.ndjson" rows (make-totals))))
(time (profile-input))
(time (profile-input))
(disassemble #'parse-resource)
(sb-profile:profile parse-resource import-resource)
(profile-input)
(sb-profile:report)
```
