async function baileyReadWord(encoded) {
    const report = state => window.webkit.messageHandlers.wordState.postMessage(state);
    try {
        const bytes = Uint8Array.from(atob(encoded), value => value.charCodeAt(0));
        const container = document.getElementById('word-document');
        const model = await docx.renderAsync(bytes, container, undefined, {
            useBase64URL: true,
            ignoreLastRenderedPageBreak: false,
            experimentalPageBreaks: false,
            renderChanges: false,
            renderComments: false
        });
        const images = Array.from(container.querySelectorAll('img'));
        await Promise.all(images.map(image => image.decode().catch(() => {})));
        await document.fonts.ready;
        const hasSkippedChunk = node => node?.type === 'altChunk'
            || (node?.children ?? []).some(hasSkippedChunk);
        report({
            ready: true,
            groups: container.querySelector('.docx-shape-group') !== null,
            missingContent: hasSkippedChunk(model.documentPart?.body)
                || images.some(image => image.naturalWidth === 0)
                || container.querySelector('.docx-ole-placeholder, .docx-smartart-placeholder, .docx-chartex-placeholder') !== null
        });
    } catch {
        report({ ready: false });
    }
}
