import { test, expect } from 'e2e';

test.describe('回転コントロール', { tags: ['controls'] }, () => {
  const ids = { slider: 'speed-slider', value: 'speed-value', pause: 'pause-button' };

  test.beforeEach(async ({ app, screen }) => {
    await app.open();
    await screen.getByTestId(ids.pause).waitFor();
  });

  test('一時停止ボタンをタップすると「再開」に切り替わる', async ({ screen }) => {
    await screen.getByTestId(ids.pause).tap();

    await expect(screen.getByTestId(ids.pause)).toHaveText(/再開/);
  });

  test('スライダーの右端をタップすると回転スピードが上がる', async ({ screen }) => {
    const slider = screen.getByTestId(ids.slider);
    const box = (await slider.boundingBox())!;

    await slider.tap({ position: { x: box.width * 0.9, y: box.height / 2 } });

    await expect(screen.getByTestId(ids.value)).not.toHaveText(/×1\.0/);
  });
  test('スライダーのつまみを右へドラッグすると回転スピードが上がる', async ({ screen }) => {
    const box = (await screen.getByTestId(ids.slider).boundingBox())!;
    const y = box.y + box.height / 2;

    // ×1.0 のつまみは左から 20% の位置
    await screen.swipe({
      from: { x: box.x + box.width * 0.2, y },
      to: { x: box.x + box.width * 0.8, y },
      duration: 600,
    });

    await expect(screen.getByTestId(ids.value)).toHaveText(/×[3-5]\.\d/);
  });

  test('一時停止中に「再開」をタップすると「一時停止」に戻る', async ({ screen }) => {
    const button = screen.getByTestId(ids.pause);
    await button.tap();
    await screen.getByRole('button', /再開/).waitFor();

    await button.tap();

    await expect(button).toHaveText(/一時停止/);
  });
});
