import { defineConfig } from 'cf/config';

export default defineConfig({
  worker: {
    name: 'redmi-buds-bar-website',
    compatibilityDate: '2026-09-09',
    workersDev: false,
    previewUrls: false,
    assets: {
      notFoundHandling: '404-page',
    },
    domains: ['buds.robin.build'],
  },
});
