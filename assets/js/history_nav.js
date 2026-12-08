// Back and forward, for the window this tool opens.
//
// The desktop window is a webview with no browser chrome: the mirror's screens
// are ordinary page loads, so the history is there and nothing shows it. Two
// arrows ask the webview's own history — and the shortcuts a browser gives the
// same two actions, because a person who has used one will reach for them before
// they look for a button.
//
// Delegated from `document`, like the rest of this folder: a LiveView patch that
// redraws the header needs no re-initialisation, and a page that never had the
// arrows costs one listener.
//
// "Back" is off on the first page and on again after that. A webview does not
// say whether it can go back or forward — `history.length` is the only witness,
// and it never shrinks — so this is the honest limit of it: the arrows are an
// affordance, and pressing one where there is nowhere to go does nothing.

const BACK_KEYS = (event) =>
  (event.altKey && event.key === "ArrowLeft") ||
  (event.metaKey && event.key === "[");

const FORWARD_KEYS = (event) =>
  (event.altKey && event.key === "ArrowRight") ||
  (event.metaKey && event.key === "]");

function go(direction) {
  if (direction === "back") {
    history.back();
  } else {
    history.forward();
  }
}

function mark() {
  const back = document.querySelector('#desktop-nav [data-nav="back"]');
  // Nothing at all to go back to: the window's first page. `<= 1` and not `< 1`
  // because a webview counts the entry it is showing.
  if (back) back.disabled = history.length <= 1;
}

document.addEventListener("click", (event) => {
  const button = event.target.closest("#desktop-nav [data-nav]");
  if (!button || button.disabled) return;
  event.preventDefault();
  go(button.dataset.nav);
});

document.addEventListener("keydown", (event) => {
  if (!document.getElementById("desktop-nav")) return;
  // The arrows are a webview's substitute for a browser's chrome, and a page
  // with a text field in front of it must keep its own arrow keys.
  const typing = event.target.closest(
    "input, textarea, select, [contenteditable]",
  );
  if (typing) return;

  if (BACK_KEYS(event)) {
    event.preventDefault();
    go("back");
  } else if (FORWARD_KEYS(event)) {
    event.preventDefault();
    go("forward");
  }
});

// A back or forward is a history event, and a whole page load is the other way
// this page arrives — the arrows are re-rendered with the page, so `mark` is
// right on both paths.
window.addEventListener("popstate", mark);
window.addEventListener("pageshow", mark);
document.addEventListener("DOMContentLoaded", mark);
mark();
