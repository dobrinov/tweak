import { ProductCard } from "./ProductCard.js";

export function ProductGrid(products) {
  return `
    <section class="grid" id="shop" aria-label="Notebooks">
      ${products.map(ProductCard).join("")}
    </section>
  `;
}
