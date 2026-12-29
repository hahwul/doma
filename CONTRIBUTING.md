# CONTRIBUTING

1. Fork it (<https://github.com/hahwul/doma/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Local checks

Build the CLI before running the specs. The picker tests use Python 3's standard library to drive a pseudo-terminal.

```sh
shards install --frozen
shards build
crystal spec
crystal tool format --check
./lib/ameba/bin/ameba.cr
```

The Linux regression job uses a release binary and disposable databases. Run it locally with the following commands.

```sh
shards build --release --no-debug
python3 bench/regression.py
python3 bench/recovery.py
python3 bench/stress.py --seconds 30
```

The benchmark measures five runs per command after warm-up on 100,000 directories with three shared tags and a fourth tag on every thousandth directory. It checks that path-only listings and sparse JSON selections take less than 65% of the JSON listing time and that peak child RSS stays under 64 MiB. Compare results on the same machine before changing either limit.

The recovery test captures 64 MiB with two parallel jobs and checks peak RSS, broken pipes, a file size limit, and a forced exit between the trash append and the SQLite commit. It checks that a failed partial purge preserves the original file, measures peak child RSS through lookups, append, restore and purge on 100,000 trash records, and compares purge times at 8,000 and 32,000 records.

The stress test pauses a prune while another process moves a registration, then runs two writers alongside listing and export readers. Increase `--seconds` for a longer run. The synchronization check uses Linux `/proc`.
