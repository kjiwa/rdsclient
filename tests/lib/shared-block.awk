# Prints the body of the shared block named by -v m=<name>.
index($0, "BEGIN SHARED: " m " ---") { p = 1; next }
index($0, "END SHARED: " m " ---") { p = 0 }
p { print }
