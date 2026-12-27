(() => {
  const revealNodes = document.querySelectorAll(".rv");
  if ("IntersectionObserver" in window && revealNodes.length) {
    const io = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add("in");
            io.unobserve(entry.target);
          }
        });
      },
      { rootMargin: "0px 0px -8% 0px", threshold: 0.05 }
    );
    revealNodes.forEach((el) => io.observe(el));
  } else {
    revealNodes.forEach((el) => el.classList.add("in"));
  }

  fetch("https://api.github.com/repos/bencolson/Parity/releases/latest", {
    headers: { Accept: "application/vnd.github+json" }
  })
    .then((r) => (r.ok ? r.json() : null))
    .then((release) => {
      if (!release || !release.tag_name) return;
      const dmg = Array.isArray(release.assets)
        ? release.assets.find((a) => a.name && a.name.endsWith(".dmg") && a.browser_download_url)
        : null;
      if (dmg) {
        document.querySelectorAll("[data-download]").forEach((a) => {
          a.setAttribute("href", dmg.browser_download_url);
        });
      }
      const readout = document.getElementById("readout");
      if (readout && !readout.textContent.includes(release.tag_name.toUpperCase())) {
        readout.textContent += ` · ${release.tag_name.toUpperCase()}`;
      }
    })
    .catch(() => {});
})();
