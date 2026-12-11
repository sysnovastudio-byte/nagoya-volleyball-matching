import { expect, test, type Page } from '@playwright/test';

/*
 * 主要な流れ（docs/08 の5章：登録・募集作成・申請・承認・キャンセル・チャット）をブラウザで通す。
 * ダミーのデータは読み込み直すと初めに戻るため、1つの試験の中では画面の中で移動する。
 * PC とスマートフォンで同じ要素を2か所に置く画面があるため、見えているものを操作する。
 */

/** 読み込み直さずに、画面の中で移動する（アプリのリンクと同じ）。 */
async function go(page: Page, path: string) {
  await page.evaluate((to) => {
    window.history.pushState({}, '', to);
    window.dispatchEvent(new PopStateEvent('popstate'));
  }, path);
}

/** 開発用の帯で、表示する利用者を切り替える（ログインの代わり）。 */
async function switchUser(page: Page, userId: string) {
  await page.getByLabel('表示する利用者').selectOption(userId);
}

function jstDate(daysFromNow: number) {
  const date = new Date(Date.now() + 9 * 60 * 60 * 1000);
  date.setUTCDate(date.getUTCDate() + daysFromNow);
  return date.toISOString().slice(0, 10);
}

const toast = (page: Page) =>
  page.getByRole('status').filter({ hasText: /。$/ }).filter({ visible: true }).first();

test('新規登録・メール認証・プロフィール登録から、募集を作って公開する', async ({ page }) => {
  await page.goto('/');
  await page.getByRole('link', { name: '新規登録' }).filter({ visible: true }).first().click();

  await page.getByLabel(/メールアドレス/).fill('e2e@example.com');
  await page.getByLabel(/パスワード/).fill('abcdefghij');
  await page.getByLabel('生年月日の年').selectOption('2000');
  await page.getByLabel('生年月日の月').selectOption('6');
  await page.getByLabel('生年月日の日').selectOption('15');
  await page.getByLabel('利用規約・プライバシーポリシーに同意する').check();
  await page.getByLabel('通報されたメッセージを、運営者が確認することに同意する').check();
  await page.getByRole('button', { name: '登録する' }).click();

  await expect(page.getByRole('heading', { level: 1, name: /メールを送りました/ })).toBeVisible();
  // 開発中はメールを送らず、画面のリンクから認証する
  await page.getByRole('link', { name: /認証/ }).filter({ visible: true }).first().click();
  await expect(
    page.getByRole('heading', { level: 1, name: 'メールアドレスを確認しました' }),
  ).toBeVisible();
  await page.getByRole('link', { name: 'プロフィールを入力する' }).click();

  await expect(page.getByRole('heading', { level: 1, name: 'プロフィールを登録' })).toBeVisible();
  await page.getByLabel(/ニックネーム/).fill('えとう');
  await page.getByLabel('経験者', { exact: true }).check();
  await page.getByRole('button', { name: '保存する' }).click();
  // 初めての登録の後はホームに戻る
  await expect(
    page.getByRole('heading', { level: 1, name: 'バレーしたい人、集まれ！' }),
  ).toBeVisible();

  await go(page, '/events/new');
  await expect(page.getByRole('heading', { level: 1, name: '募集を作る' })).toBeVisible();
  await page.getByLabel(/タイトル/).fill('E2E の練習会');
  await page.getByLabel('日付').fill(jstDate(7));
  await page.getByLabel('開始時刻').selectOption('13:00');
  await page.getByLabel(/終了時刻/).selectOption('16:00');
  await page.getByLabel(/開催地/).selectOption('名古屋市');
  await page.getByLabel(/^区/).selectOption('中区');
  await page.getByLabel('初心者', { exact: true }).check();
  await page.getByLabel(/募集人数/).fill('8');
  await page.getByLabel(/参加費/).fill('300');
  await page.getByLabel(/開催場所住所/).fill('ダミー住所E2E（架空）');
  await page.getByLabel(/施設名/).fill('ダミー体育館E2E');
  await page.getByRole('button', { name: '内容を確認する' }).click();
  await page.getByRole('button', { name: '公開する' }).click();

  await expect(page.getByRole('heading', { level: 1, name: 'E2E の練習会' })).toBeVisible();
  await expect(toast(page)).toHaveText('募集を公開しました。');
  await expect(page.getByText('ダミー住所E2E（架空）')).toBeVisible();
});

test('応募・承認・会話・キャンセルを、参加する人と主催者を切り替えて通す', async ({ page }) => {
  await page.goto('/');
  await switchUser(page, 'dev-user-a');

  // 参加する人：応募する
  await go(page, '/events/dev-beginner-afternoon');
  await page.getByRole('button', { name: '応募する' }).filter({ visible: true }).first().click();
  await expect(toast(page)).toHaveText('応募しました。');
  await expect(page.getByText('承認待ち').filter({ visible: true }).first()).toBeVisible();
  await expect(page.getByText('ダミー住所A（架空）')).toHaveCount(0);

  // 主催者：承認する
  await switchUser(page, 'dev-user-b');
  await go(page, '/events/dev-beginner-afternoon/applicants');
  await page.getByRole('button', { name: 'あおいさんを承認する' }).click();
  await expect(toast(page)).toHaveText('あおいさんの参加を承認しました。');

  // 参加する人：住所が見え、会話で送り、キャンセルする
  await switchUser(page, 'dev-user-a');
  await go(page, '/events/dev-beginner-afternoon');
  await expect(
    page.getByText('ダミー住所A（架空）').filter({ visible: true }).first(),
  ).toBeVisible();

  await go(page, '/conversations/dev-conv-question');
  const input = page.getByRole('textbox', { name: 'メッセージ' });
  await input.fill('当日はよろしくお願いします。');
  await page.getByRole('button', { name: '送信' }).click();
  await expect(page.getByText('当日はよろしくお願いします。')).toBeVisible();
  await expect(input).toHaveValue('');

  await go(page, '/events/dev-beginner-afternoon');
  await page
    .getByRole('button', { name: '参加をキャンセルする' })
    .filter({ visible: true })
    .first()
    .click();
  await page
    .getByRole('group', { name: '参加のキャンセルの確認' })
    .filter({ visible: true })
    .first()
    .getByRole('button', { name: '参加をキャンセルする' })
    .click();
  await expect(toast(page)).toHaveText('参加をキャンセルしました。');
  await expect(page.getByText('ダミー住所A（架空）')).toHaveCount(0);
});
