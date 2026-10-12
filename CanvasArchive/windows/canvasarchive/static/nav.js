(function () {
  "use strict";

  // Mobile section menu toggle.
  var toggle = document.querySelector(".sidebar .menu-toggle");
  var sidebar = document.querySelector(".sidebar");
  if (toggle && sidebar) {
    if (window.matchMedia("(max-width: 44rem)").matches) {
      sidebar.classList.add("collapsed");
    }
    toggle.addEventListener("click", function () {
      var collapsed = sidebar.classList.toggle("collapsed");
      toggle.setAttribute("aria-expanded", String(!collapsed));
    });
  }

  // "Expand / collapse all" for module and file-tree <details>.
  var groups = document.querySelectorAll(".module, ul.tree details");
  if (groups.length > 1) {
    var bar = document.querySelector(".content h2");
    if (bar) {
      var btn = document.createElement("button");
      btn.type = "button";
      btn.className = "menu-toggle";
      btn.style.display = "inline-block";
      btn.style.marginLeft = "0.75rem";
      btn.textContent = "Toggle all";
      bar.appendChild(btn);
      btn.addEventListener("click", function () {
        var anyOpen = Array.prototype.some.call(groups, function (d) { return d.open; });
        Array.prototype.forEach.call(groups, function (d) { d.open = !anyOpen; });
      });
    }
  }
})();
