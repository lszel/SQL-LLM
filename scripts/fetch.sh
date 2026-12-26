#!/usr/bin/env bash
set -euo pipefail

dir=/models
url='https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF/resolve/f464e0ecdd15cd44fbf45921c82fa6f5ede197b3/SLMAgents-Text2SQL-R1-1.5B-Q8_0.gguf'
expected=387ef7586c737f80cf9b45fbfff41b437af838d508fe840b86af993c98f5c62a
cd "$dir"
model=Text2SQL-Q8_0.gguf
parts=(00{00..98}.bin)

verify() {
  printf '%s  %s\n' "$expected" "$1" | sha256sum --check
}

# Reuse a complete cache from the old range downloader.
if [[ ! -f $model ]]; then
  cached=(*.bin)
  if [[ ${#cached[@]} == 99 && "${cached[*]}" == "${parts[*]}" ]]; then
    echo "Combining previously downloaded parts..."
    cat "${parts[@]}" > "$model.partial"
  else
    echo "Downloading the GGUF model..."
    curl -fsSL --retry 4 -o "$model.partial" "$url"
  fi
  verify "$model.partial"
  mv "$model.partial" "$model"
else
  verify "$model"
fi

# MariaDB reads bounded chunks with LOAD_FILE. Only the GGUF is persistent.
echo "Preparing local import files..."
split -b 16777216 -d -a 4 --additional-suffix=.bin "$model" ''
chmod 644 "${parts[@]}"
sha256sum "${parts[@]}" | awk '
  BEGIN {printf "["}
  {printf "%s\n    \"%s\"", (NR > 1 ? "," : ""), $1}
  END {print "\n]"}
' > parts.json
