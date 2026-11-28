export function Nav() {
  return `
    <header class="nav">
      <a class="logo" href="./">Fieldnotes</a>
      <nav aria-label="Main">
        <a href="#shop">Shop</a>
        <a href="#journal">Journal</a>
        <a href="#stockists">Stockists</a>
        <a class="cart" href="#cart" aria-label="Cart">
          <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 7h12l-1 13H7z"/><path d="M9 7a3 3 0 0 1 6 0"/></svg>
        </a>
      </nav>
    </header>
  `;
}
