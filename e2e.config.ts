import type { E2EConfig } from 'e2e';

export default {
  // Add an engine here when your tests need to drive an app.
  targets: [{ name: 'default', platform: 'custom' }],
} satisfies E2EConfig;
