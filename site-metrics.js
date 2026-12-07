// One counter covers both the résumé and the project page.
(function () {
    const counterId = 112091636;
    window.ym = window.ym || function () {
        (window.ym.a = window.ym.a || []).push(arguments);
    };
    window.ym.l = window.ym.l || Date.now();

    const tag = document.createElement('script');
    tag.async = true;
    tag.src = 'https://mc.yandex.ru/metrika/tag.js?id=' + counterId;
    document.head.appendChild(tag);
    window.ym(counterId, 'init', {
        webvisor: true, clickmap: true, accurateTrackBounce: true, trackLinks: true
    });
    const pageLang = (document.documentElement.lang || 'ru').slice(0, 2).toLowerCase();
    window.ym(counterId, 'params', { page_lang: pageLang === 'en' ? 'en' : 'ru' });

    function goal(name) {
        window.ym(counterId, 'reachGoal', name);
    }

    document.addEventListener('click', function (event) {
        const control = event.target.closest && event.target.closest('a, button');
        if (!control) return;

        if (control.dataset.contactIntent === 'job') goal('job_contact_click');
        if (control.dataset.contactIntent === 'project') goal('project_contact_click');
        if (control.id === 'btn-3d-viewer') goal('open_3d');
        if (control.tagName !== 'A') return;

        if (control.pathname.toLowerCase().endsWith('.pdf')) goal('pdf_download');
        if (control.hostname === 't.me' && control.pathname.toLowerCase() === '/anvart86') {
            goal('telegram_click');
        }
    }, true);
})();
