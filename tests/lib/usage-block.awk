# Prints the first fenced block under "## Usage".
/^## / { usage = ($0 == "## Usage") }
usage && /^```/ { if (inside) exit; inside = 1; next }
inside { print }
