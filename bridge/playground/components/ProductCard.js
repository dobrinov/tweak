export function ProductCard({ name, swatch }) {
  return `
    <article class="card">
      <span class="swatch" style="background: ${swatch}"></span>
      <h2>${name}</h2>
    </article>
  `;
}
