# Links to the retired intranet host point at the wiki instead.
#
# `html` runs before the page becomes Markdown, so the rule sees the markup the
# site exported: hrefs, srcs and the text between tags alike.
Regex.replace(~r{href="https://intranet\.example\.com/([^"]+)"}, html, fn _, path ->
  ~s(href="/intranet/#{path}")
end)
