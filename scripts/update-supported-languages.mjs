import { readFileSync, writeFileSync } from 'node:fs';

const catalog = JSON.parse(readFileSync(new URL('../NowThis/Localizable.xcstrings', import.meta.url), 'utf8'));
const languages = new Set([catalog.sourceLanguage]);

for (const entry of Object.values(catalog.strings)) {
  if (entry.extractionState === 'stale') continue;
  for (const language of Object.keys(entry.localizations ?? {})) {
    languages.add(language);
  }
}

const displayNames = new Intl.DisplayNames('en', { type: 'language', fallback: 'none' });
const names = [...languages].map(language => {
  const name = displayNames.of(language);
  if (!name) throw new Error(`No English display name for ${language}`);
  return name;
});
names.sort(new Intl.Collator('en').compare);
const list = new Intl.ListFormat('en').format(names)
  .replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
const pageURL = new URL('../index.html', import.meta.url);
const page = readFileSync(pageURL, 'utf8');
const languageList = /(<p id="app-languages">)[^<]*(<\/p>)/;

if (!languageList.test(page)) throw new Error('Missing app language paragraph in index.html');
const updatedPage = page.replace(languageList, (_, open, close) => `${open}${list}.${close}`);

if (process.argv.includes('--check')) {
  if (updatedPage !== page) {
    console.error('Run node scripts/update-supported-languages.mjs to refresh the app languages.');
    process.exitCode = 1;
  }
} else if (updatedPage !== page) {
  writeFileSync(pageURL, updatedPage);
}
