debug_scrub_patterns() {
  # A private key over several lines (plain-text logs): from its BEGIN line to the END line, collected before anything else (a key whose END
  # never comes is cut from BEGIN to the end of the input by the last rule)
  sed -E -e '/-----BEGIN [A-Z ]*PRIVATE KEY-----/{:k;/-----END [A-Z ]*PRIVATE KEY-----/!{$!{N;bk}};s/-----BEGIN [A-Z ]*PRIVATE KEY-----.*-----END [A-Z ]*PRIVATE KEY-----/[redacted private key]/}' \
    -e 's/(gh[pousr]_|github_pat_|sk-|glpat-)[A-Za-z0-9_-]{16,}/[redacted]/g' \
    -e 's/([Bb]earer )[A-Za-z0-9._~+\/=-]{16,}/\1[redacted]/g' \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----[^"]*/[redacted private key]/g'
}
