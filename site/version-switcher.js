// Edition switcher for the published book.
//
// The site holds one mdbook build per edition, side by side:
//   <site>/versions.json, <site>/5.5/..., <site>/trunk/...
// (see site/README.md). This script finds the site root from mdbook's
// path_to_root, reads versions.json and adds a selector to the menu bar
// that opens the same page in another edition. In a local build there is
// no versions.json, and the script does nothing.
(function () {
  "use strict";
  if (typeof path_to_root === "undefined" || !window.fetch) return;

  var editionRoot = new URL(path_to_root || "./", window.location.href);
  var siteRoot = new URL("../", editionRoot);
  var here = editionRoot.pathname.replace(/\/$/, "").split("/").pop();

  function pageWithinEdition() {
    var href = window.location.href.split("#")[0];
    var page = href.slice(editionRoot.href.length);
    return page === "" ? "index.html" : page;
  }

  function go(edition) {
    var target = new URL(edition.path, siteRoot);
    var candidate = new URL(pageWithinEdition(), target);
    var hash = window.location.hash;
    fetch(candidate.href, { method: "HEAD" })
      .then(function (r) {
        window.location.href = r.ok ? candidate.href + hash : target.href;
      })
      .catch(function () { window.location.href = target.href; });
  }

  function addSelector(editions, current) {
    var buttons = document.querySelector("#menu-bar .right-buttons");
    if (!buttons) return;
    var select = document.createElement("select");
    select.className = "edition-switcher";
    select.setAttribute("aria-label", "Edition");
    select.title = "Switch edition";
    editions.forEach(function (e) {
      var opt = document.createElement("option");
      opt.value = e.name;
      opt.textContent = e.label;
      if (e === current) opt.selected = true;
      select.appendChild(opt);
    });
    select.addEventListener("change", function () {
      var e = editions.filter(function (x) { return x.name === select.value; })[0];
      if (e && e !== current) go(e);
    });
    buttons.insertBefore(select, buttons.firstChild);

    var pdf = new URL("ocaml-gc.pdf", editionRoot);
    fetch(pdf.href, { method: "HEAD" }).then(function (r) {
      if (!r.ok) return;
      var a = document.createElement("a");
      a.href = pdf.href;
      a.className = "edition-pdf";
      a.title = "This edition as a PDF";
      a.textContent = "PDF";
      buttons.insertBefore(a, select.nextSibling);
    }).catch(function () {});
  }

  function addBanner(editions, current) {
    if (!current.banner) return;
    var main = document.querySelector("#content main");
    if (!main) return;
    var stable = editions.filter(function (e) { return e.default; })[0];
    var div = document.createElement("div");
    div.className = "edition-banner";
    div.appendChild(document.createTextNode(current.banner + " "));
    if (stable && stable !== current) {
      var a = document.createElement("a");
      a.href = "#";
      a.textContent = "Read the " + stable.label + " edition.";
      a.addEventListener("click", function (ev) { ev.preventDefault(); go(stable); });
      div.appendChild(a);
    }
    main.insertBefore(div, main.firstChild);
  }

  fetch(new URL("versions.json", siteRoot).href)
    .then(function (r) { return r.ok ? r.json() : null; })
    .then(function (v) {
      if (!v || !v.editions) return;
      var current = v.editions.filter(function (e) {
        return e.path.replace(/\/$/, "") === here;
      })[0];
      if (!current) return;
      addSelector(v.editions, current);
      addBanner(v.editions, current);
    })
    .catch(function () {});
})();
