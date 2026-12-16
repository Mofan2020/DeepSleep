(() => {
  "use strict";

  const root = document.documentElement;
  root.classList.add("js");

  const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  /* ---------- Current year ---------- */
  const yearEl = document.getElementById("year");
  if (yearEl) yearEl.textContent = String(new Date().getFullYear());

  /* ---------- Header scrolled state ---------- */
  const header = document.getElementById("site-header");
  if (header) {
    const onScroll = () => header.classList.toggle("scrolled", window.scrollY > 24);
    onScroll();
    window.addEventListener("scroll", onScroll, { passive: true });
  }

  /* ---------- Reveal on scroll ---------- */
  const revealItems = Array.from(document.querySelectorAll("[data-reveal]"));
  if (reduceMotion || !("IntersectionObserver" in window)) {
    revealItems.forEach((el) => el.classList.add("is-visible"));
  } else {
    const groups = [".bento", ".tool-grid", ".privacy-grid"];
    groups.forEach((selector) => {
      const parent = document.querySelector(selector);
      if (!parent) return;
      const children = Array.from(parent.querySelectorAll(":scope > [data-reveal]"));
      children.forEach((child, index) => {
        child.style.transitionDelay = `${Math.min(index, 6) * 55}ms`;
      });
    });

    const revealObserver = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (!entry.isIntersecting) return;
          const el = entry.target;
          el.classList.add("is-visible");
          revealObserver.unobserve(el);
          window.setTimeout(() => {
            el.style.transitionDelay = "";
          }, 1200);
        });
      },
      { rootMargin: "0px 0px -8% 0px", threshold: 0.12 }
    );
    revealItems.forEach((el) => revealObserver.observe(el));
  }

  /* ---------- Nav active section ---------- */
  const navLinks = Array.from(document.querySelectorAll(".nav-links a"));
  const sections = navLinks
    .map((link) => document.querySelector(link.getAttribute("href")))
    .filter(Boolean);

  if (sections.length) {
    let ticking = false;
    const updateActive = () => {
      ticking = false;
      const marker = window.innerHeight * 0.36;
      let current = null;
      sections.forEach((section) => {
        if (section.getBoundingClientRect().top <= marker) current = section.id;
      });
      navLinks.forEach((link) => {
        link.classList.toggle("active", current !== null && link.getAttribute("href") === `#${current}`);
      });
    };
    const onNavScroll = () => {
      if (ticking) return;
      ticking = true;
      window.requestAnimationFrame(updateActive);
    };
    updateActive();
    window.addEventListener("scroll", onNavScroll, { passive: true });
    window.addEventListener("resize", onNavScroll);
  }

  /* ---------- Pointer glow ---------- */
  if (!reduceMotion && window.matchMedia("(hover: hover) and (pointer: fine)").matches) {
    window.addEventListener(
      "pointermove",
      (event) => {
        root.style.setProperty("--mx", `${event.clientX}px`);
        root.style.setProperty("--my", `${event.clientY}px`);
      },
      { passive: true }
    );
  }

  /* ---------- Hero mockup demo toggles ---------- */
  const demoToggles = Array.from(document.querySelectorAll("[data-demo-toggle]"));
  const demoTitle = document.getElementById("demo-status-title");
  const demoSub = document.getElementById("demo-status-sub");
  const demoPill = document.getElementById("demo-status-pill");

  const updateDemo = () => {
    const active = demoToggles.filter((btn) => btn.classList.contains("on"));
    demoToggles.forEach((btn) => {
      btn.setAttribute("aria-pressed", btn.classList.contains("on") ? "true" : "false");
    });
    if (!demoTitle || !demoSub || !demoPill) return;

    if (active.length === 0) {
      demoTitle.textContent = "允许正常睡眠";
      demoSub.textContent = "所有保持项已关闭";
      demoPill.classList.add("off");
      demoPill.innerHTML = '<span class="live-dot" style="background:#9fb4d3;box-shadow:none"></span> 允许睡眠';
    } else {
      const names = active.map((btn) => btn.dataset.name).filter(Boolean);
      const isDefault = names.length === 3 && active.every((btn) => btn.getAttribute("aria-pressed") === "true");
      demoTitle.textContent =
        isDefault ? "已保持清醒 2 小时 18 分" : `已开启 ${active.length} 项保持`;
      demoSub.textContent = names.join(" · ");
      demoPill.classList.remove("off");
      demoPill.innerHTML = '<span class="live-dot"></span> 保持清醒中';
    }
  };

  demoToggles.forEach((btn) => {
    btn.addEventListener("click", () => {
      btn.classList.toggle("on");
      updateDemo();
    });
  });

  /* ---------- Copy buttons ---------- */
  const copyText = async (text) => {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(text);
      return;
    }
    const area = document.createElement("textarea");
    area.value = text;
    area.setAttribute("readonly", "");
    area.style.position = "fixed";
    area.style.opacity = "0";
    document.body.appendChild(area);
    area.select();
    document.execCommand("copy");
    area.remove();
  };

  const copyTimers = new WeakMap();
  document.querySelectorAll("[data-copy]").forEach((button) => {
    button.addEventListener("click", async () => {
      const value = button.getAttribute("data-copy") || "";
      const label = button.querySelector("span");
      const original = label ? label.textContent : "";
      try {
        await copyText(value);
        button.classList.add("is-copied");
        if (label) label.textContent = "已复制";
      } catch (error) {
        if (label) label.textContent = "复制失败";
      }
      window.clearTimeout(copyTimers.get(button));
      copyTimers.set(
        button,
        window.setTimeout(() => {
          button.classList.remove("is-copied");
          if (label) label.textContent = original || "复制";
        }, 1800)
      );
    });
  });
})();
