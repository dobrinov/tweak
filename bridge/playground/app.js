// Fieldnotes: a small shop page for practising with Tweak.
// Each component returns HTML; app.js puts them together.
import { Nav } from "./components/Nav.js";
import { Hero } from "./components/Hero.js";
import { ProductGrid } from "./components/ProductGrid.js";

const products = await fetch("./data/products.json").then((r) => r.json());

document.getElementById("app").innerHTML = `
  ${Nav()}
  <main>
    ${Hero()}
    ${ProductGrid(products)}
  </main>
`;
