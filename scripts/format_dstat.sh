#!/bin/bash
# filter_csv.sh
# Usage: ./filter_csv.sh input.csv output.csv

# Vérifie les arguments
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <input_csv> <output_csv>"
    exit 1
fi

INPUT="$1"
OUTPUT="$2"

# Filtrer le CSV
awk -F, 'NF == 3 {
    valid=1
    for(i=1;i<=3;i++) {
        if($i !~ /^-?[0-9]+(\.[0-9]+)?$/) { valid=0; break }
    }
    if(valid) print
}' "$INPUT" > "$OUTPUT"

echo "Filtered CSV saved to $OUTPUT"

