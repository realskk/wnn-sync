'use strict';
// Retain checked rows across index jumps; only the confirmation form submits them.
for (const form of document.querySelectorAll('[data-selection-form]')) {
  const selected = new Set();
  const retained = document.createElement('div');
  retained.hidden = true;
  form.append(retained);
  const boxes = () => [...form.querySelectorAll('input[type="checkbox"][name="entry"]')];
  const remember = () => {
    for (const box of boxes()) {
      if (box.checked) selected.add(box.value);
      else selected.delete(box.value);
    }
  };
  const render = () => {
    const visible = new Set();
    for (const box of boxes()) {
      visible.add(box.value);
      box.checked = selected.has(box.value);
    }
    retained.replaceChildren();
    for (const value of selected) {
      if (visible.has(value)) continue;
      const input = document.createElement('input');
      input.type = 'hidden';
      input.name = 'entry';
      input.value = value;
      retained.append(input);
    }
    const label = form.querySelector('[data-selection-count]');
    if (label) label.textContent = `${selected.size}件選択`;
    for (const button of form.querySelectorAll('button')) button.disabled = selected.size === 0 || selected.size > 100;
  };
  form.addEventListener('change', () => { remember(); render(); });
  form.addEventListener('wnn-before-replace', remember);
  form.addEventListener('wnn-rows-added', render);
  remember();
  render();
}

const loader = document.querySelector('#page-loader');
const tbody = document.querySelector('#word-rows');
const rail = document.querySelector('[data-kana-index]');
if (loader && tbody) {
  const status = loader.querySelector('[data-load-status]');
  const link = loader.querySelector('[data-next-link]');
  const empty = document.querySelector('#empty-entries');
  const form = tbody.closest('form');
  let generation = 0;
  let appendController = null;
  let jumpController = null;
  let failed = false;
  let indexPending = false;
  let dragging = false;
  let index = -1;
  let committedIndex = -1;
  let jumpTimer = null;
  let lastJump = 0;
  let hideTimer = null;
  let reflect = () => {};
  let placeRail = () => {};

  const sameOrigin = value => {
    const url = new URL(value, window.location.href);
    if (url.origin !== window.location.origin) throw new Error('origin');
    return url;
  };
  const pageRequest = async (url, controller) => {
    const response = await fetch(sameOrigin(url), {
      signal: controller.signal, credentials: 'same-origin', headers: {'Accept': 'application/json'}
    });
    if (!response.ok) throw new Error('response');
    return response.json();
  };
  const applyPage = (page, replace) => {
    const parsed = document.createElement('tbody');
    parsed.innerHTML = page.html;
    if (replace) {
      form?.dispatchEvent(new Event('wnn-before-replace'));
      tbody.replaceChildren(...parsed.children);
    } else tbody.append(...parsed.children);
    loader.dataset.nextApi = page.next_api || '';
    link.hidden = !page.next_url;
    if (page.next_url) link.href = page.next_url;
    link.textContent = '続きを表示';
    if (empty) empty.hidden = !!tbody.children.length;
    status.textContent = page.next_api ? 'スクロールすると続きを読み込みます。' : '一覧の末尾です。';
    form?.dispatchEvent(new Event('wnn-rows-added'));
  };
  const loadMore = async () => {
    if (appendController || indexPending || dragging || failed || !loader.dataset.nextApi) return;
    const controller = new AbortController();
    appendController = controller;
    const revision = generation;
    status.textContent = '読み込み中…';
    try {
      const page = await pageRequest(loader.dataset.nextApi, controller);
      if (revision === generation) applyPage(page, false);
    } catch (error) {
      if (error.name !== 'AbortError' && revision === generation) {
        failed = true;
        status.textContent = '続きを読み込めませんでした。「続きを表示」から再試行できます。';
      }
    } finally {
      if (appendController === controller) appendController = null;
    }
  };

  if (rail && 'PointerEvent' in window && 'AbortController' in window) {
    // Start beside the table, then settle at the viewport centre. Reuse the
    // scroll check below; there is no polling timer. Freeze during a drag so
    // returning the table to its top cannot move the letters under the pointer.
    placeRail = () => {
      if (dragging) return;
      const labelHeight = rail.querySelector('.kana-rail-label').offsetHeight;
      const fullHeight = Math.min(window.innerHeight * 0.72, 720);
      const centredTop = (window.innerHeight - fullHeight + labelHeight) / 2;
      const top = Math.max(tbody.closest('table').getBoundingClientRect().top + labelHeight, centredTop);
      const height = Math.max(0, Math.min(fullHeight, window.innerHeight - top - 24));
      rail.style.top = `${top}px`;
      rail.style.height = `${height}px`;
      rail.classList.add('positioned');
    };
    placeRail();
    const ticks = [...rail.querySelectorAll('[data-kana]')];
    const letters = ticks.map(tick => tick.dataset.kana);
    const bubble = document.createElement('span');
    bubble.className = 'kana-bubble';
    bubble.hidden = true;
    const letterLabel = document.createElement('strong');
    const detail = document.createElement('small');
    bubble.append(letterLabel, detail);
    rail.setAttribute('role', 'slider');
    rail.setAttribute('tabindex', '0');
    rail.setAttribute('aria-orientation', 'vertical');
    rail.setAttribute('aria-valuemin', '0');
    rail.setAttribute('aria-valuemax', String(letters.length - 1));
    rail.setAttribute('aria-label', '読みの索引。上下にドラッグ、または矢印キーで移動');
    for (const tick of ticks) tick.tabIndex = -1;
    const position = y => {
      const rect = rail.getBoundingClientRect();
      return Math.max(0, Math.min(ticks.length - 1, Math.floor((y - rect.top) / rect.height * ticks.length)));
    };
    const readingIndex = reading => {
      let char = (reading || '').normalize('NFKC').charAt(0);
      if (char >= 'ァ' && char <= 'ヶ') char = String.fromCharCode(char.charCodeAt(0) - 0x60);
      char = char.normalize('NFD').charAt(0);
      const small = 'ぁぃぅぇぉっゃゅょゎ';
      if (small.includes(char) && char) char = 'あいうえおつやゆよわ'[small.indexOf(char)];
      let result = 0;
      for (let i = 0; i < letters.length; i++) if (letters[i] <= char) result = i;
      return result;
    };
    const mark = (target, show = false, reading = '') => {
      index = target;
      for (let i = 0; i < ticks.length; i++) {
        ticks[i].classList.toggle('current', i === target);
        if (i === target) ticks[i].setAttribute('aria-current', 'location');
        else ticks[i].removeAttribute('aria-current');
      }
      rail.setAttribute('aria-valuenow', String(target));
      rail.setAttribute('aria-valuetext', letters[target]);
      ticks[target].append(bubble);
      letterLabel.textContent = letters[target];
      detail.textContent = reading;
      if (show) {
        clearTimeout(hideTimer);
        bubble.hidden = false;
      }
    };
    const hideLater = () => {
      clearTimeout(hideTimer);
      hideTimer = window.setTimeout(() => { if (!dragging) bubble.hidden = true; }, 1200);
    };
    const fetchIndex = async (target, revision) => {
      lastJump = performance.now();
      const controller = new AbortController();
      jumpController = controller;
      const api = sameOrigin(rail.dataset.api);
      api.searchParams.set('kana', letters[target]);
      status.textContent = `「${letters[target]}」の位置を読み込み中…`;
      try {
        const page = await pageRequest(api, controller);
        if (revision !== generation) return;
        applyPage(page, true);
        committedIndex = target;
        failed = false;
        mark(target, dragging, page.first_reading || '該当する語はありません');
        const destination = sameOrigin(ticks[target].href);
        history.replaceState(null, '', destination);
        // The fixed rail stays under the pointer while the table returns to its top.
        tbody.closest('table').scrollIntoView({block: 'start', behavior: 'instant'});
      } catch (error) {
        if (error.name !== 'AbortError' && revision === generation) {
          failed = true;
          status.textContent = '移動先を読み込めませんでした。前の一覧を表示しています。';
          link.href = ticks[target].href;
          link.textContent = 'この位置を開く';
          link.hidden = false;
          detail.textContent = '通信に失敗しました';
          if (!dragging && committedIndex >= 0) mark(committedIndex);
        }
      } finally {
        if (jumpController === controller) jumpController = null;
        if (revision === generation) indexPending = false;
      }
    };
    const queueIndex = (target, force = false) => {
      if (!force && target === index) return;
      mark(target, true);
      indexPending = true;
      ++generation;
      appendController?.abort();
      jumpController?.abort();
      clearTimeout(jumpTimer);
      const revision = generation;
      const delay = Math.max(0, 100 - (performance.now() - lastJump));
      jumpTimer = window.setTimeout(() => { jumpTimer = null; fetchIndex(target, revision); }, delay);
    };
    rail.addEventListener('pointerdown', event => {
      if (event.button !== 0 || dragging) return;
      event.preventDefault();
      dragging = true;
      rail.classList.add('dragging');
      document.documentElement.classList.add('wnn-index-dragging');
      rail.focus({preventScroll: true});
      rail.setPointerCapture(event.pointerId);
      queueIndex(position(event.clientY), true);
    });
    rail.addEventListener('pointermove', event => {
      if (dragging && rail.hasPointerCapture(event.pointerId)) queueIndex(position(event.clientY));
    });
    const finish = event => {
      if (!dragging || !rail.hasPointerCapture(event.pointerId)) return;
      dragging = false;
      rail.classList.remove('dragging');
      document.documentElement.classList.remove('wnn-index-dragging');
      rail.releasePointerCapture(event.pointerId);
      placeRail();
      hideLater();
    };
    rail.addEventListener('pointerup', finish);
    rail.addEventListener('pointercancel', finish);
    rail.addEventListener('lostpointercapture', () => {
      dragging = false;
      rail.classList.remove('dragging');
      document.documentElement.classList.remove('wnn-index-dragging');
      placeRail();
      hideLater();
    });
    rail.addEventListener('click', event => event.preventDefault());
    rail.addEventListener('keydown', event => {
      const delta = {ArrowDown: 1, ArrowUp: -1, PageDown: 5, PageUp: -5}[event.key];
      let target;
      if (event.key === 'Home') target = 0;
      else if (event.key === 'End') target = ticks.length - 1;
      else if (delta) target = Math.max(0, Math.min(ticks.length - 1, index + delta));
      else return;
      event.preventDefault();
      queueIndex(target, true);
      hideLater();
    });
    reflect = () => {
      if (dragging || indexPending || !tbody.rows.length) return;
      // Binary search keeps ordinary scrolling cheap even after many page loads.
      let low = 0, high = tbody.rows.length - 1;
      while (low < high) {
        const middle = Math.floor((low + high) / 2);
        if (tbody.rows[middle].getBoundingClientRect().bottom < 80) low = middle + 1;
        else high = middle;
      }
      const row = tbody.rows[low];
      committedIndex = readingIndex(row.dataset.reading);
      mark(committedIndex, false, row.dataset.reading);
    };
    committedIndex = rail.dataset.current ? letters.indexOf(rail.dataset.current) : readingIndex(tbody.rows[0]?.dataset.reading);
    mark(Math.max(0, committedIndex));
  }

  if ('IntersectionObserver' in window) {
    const observer = new IntersectionObserver(entries => {
      if (entries.some(entry => entry.isIntersecting)) loadMore();
    }, {rootMargin: '300px'});
    observer.observe(loader);
  }
  let scheduled = false;
  let positionFrame = null;
  const checkPosition = () => {
    scheduled = false;
    reflect();
    if (loader.getBoundingClientRect().top < window.innerHeight + 300) loadMore();
  };
  const schedulePosition = () => {
    if (positionFrame === null) {
      positionFrame = window.setTimeout(() => {
        positionFrame = null;
        placeRail();
      }, 16);
    }
    if (!scheduled) {
      scheduled = true;
      window.setTimeout(checkPosition, 80);
    }
  };
  window.addEventListener('scroll', schedulePosition, {passive: true});
  window.addEventListener('resize', schedulePosition, {passive: true});
  window.setTimeout(checkPosition, 150);
}
