import type { E2EConfig } from 'e2e';
import { mobile } from '@e2e-dev/mobile';

export default {
  targets: [
    {
      name: 'ios',
      engine: mobile({ platform: 'ios' }),
      // Build and install first:
      //   flutter build ios --simulator --debug
      //   xcrun simctl install booted build/ios/iphonesimulator/Runner.app
      app: { bundleId: 'com.hashimotojunichi.miseMetalFlutter' },
    },
  ],
  workers: 1,
} satisfies E2EConfig;
