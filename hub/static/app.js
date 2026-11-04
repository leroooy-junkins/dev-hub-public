// Hover tooltip for any element carrying data-tip (chart bars).
(() => {
  const tip = () => document.getElementById("tip");
  const hide = () => { const t = tip(); if (t) t.hidden = true; };
  const show = (e) => {
    const el = e.target.closest && e.target.closest("[data-tip]");
    const t = tip();
    if (!t) return;
    if (!el) { t.hidden = true; return; }
    t.textContent = el.getAttribute("data-tip");
    t.hidden = false;
    const pad = 14, w = t.offsetWidth, h = t.offsetHeight;
    let x = e.clientX + pad, y = e.clientY - h - pad;
    if (x + w > window.innerWidth - 8) x = e.clientX - w - pad;
    x = Math.max(8, Math.min(x, window.innerWidth - w - 8));
    if (y < 8) y = e.clientY + pad;
    t.style.left = x + "px";
    t.style.top = y + "px";
  };
  // mouse: follow the pointer; touch and pen have no hover, so a tap shows (or hides) the tip
  document.addEventListener("pointermove", (e) => { if (e.pointerType === "mouse") show(e); });
  document.addEventListener("pointerdown", (e) => { if (e.pointerType !== "mouse") show(e); });
  document.documentElement.addEventListener("pointerleave", hide);
  // the tip is position:fixed, so any scroll (page or inner .scroll box) would strand it
  window.addEventListener("scroll", hide, { capture: true, passive: true });
})();
