// The on-demand e2e bundle's renderer: a fixed picture, the source's first
// line in its <title>.
chi.defineRenderer({
  render(source) {
    const first = source.split("\n")[0].replace(/[<&]/g, "");
    return `<svg xmlns="http://www.w3.org/2000/svg" width="100%" viewBox="0 0 240 60"><title>${first}</title><rect width="240" height="60" rx="6" fill="#5aa9ff"/></svg>`;
  },
});
