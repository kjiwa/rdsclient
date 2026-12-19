# Prints the last "=== docker ===" section of a stub log from its "run" word on.
/^=== docker ===$/ { block = ""; in_block = 1; run = 0; next }
in_block && /^=== / { in_block = 0 }
in_block && $0 == "run" { run = 1 }
in_block && run { block = block $0 ORS }
END { printf "%s", block }
