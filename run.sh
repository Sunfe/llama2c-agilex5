#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd -- "$root"
# Restore the application bit even if a Windows extractor discarded ZIP modes.
[[ -x sw/run_fpga ]] || chmod u+x sw/run_fpga
exec bash tools/run_board.sh models/stories15M.bin -z models/tokenizer.bin "$@"
