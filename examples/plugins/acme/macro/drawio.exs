# The deployment's own drawing for two macros, and no opinion about the rest.
#
# `macro["name"]` is Confluence's own `ac:name`, so the same script answers for a
# macro the mirror has never heard of and for one it draws itself. Answering
# `nil` declines: the mirror keeps whatever it would have drawn.
case macro["name"] do
  "drawio" ->
    ~s(<figure class="drawio"><img src="/drawio/#{macro["attrs"]["diagram-name"]}.png"></figure>)

  "toc" ->
    ~s(<nav class="ours">a table of contents of the deployment's own</nav>)

  _another ->
    nil
end
