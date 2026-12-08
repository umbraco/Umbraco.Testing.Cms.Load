// Test page for the HeavyPage scenario. Not part of the measured product.
//
// GET /loadtest-heavy renders a page the way many real Umbraco sites build
// one in a template: a two-level navigation menu from the content roots, then
// a listing of published items, each with its breadcrumb, its URL and every
// one of its property values. Nothing here is slow on purpose. Each step is an
// ordinary call into Umbraco - the published-content cache, its tree
// navigation, the URL provider and the property value converters - so a
// change in what those cost between Umbraco versions shows on this page, and
// the page's own code (string building) stays small next to them.
//
// The work is fixed: the same tree walk in the same order, capped by the
// constants below, so every request on every version does the same amount of
// it on the same seeded content. The page ends with the counts it reached
// (nodes, urls, values); compare them between versions to see that both did
// the same work.
//
// Only published roots are used. The seeder leaves some roots unpublished,
// and looking one of those up by id on Umbraco 17.8.2 is the request path
// that locked that version up (see the README); this page is for measuring
// cost, not for repeating that lock-up.
//
// Calls only what exists from Umbraco 13 to 19 with the same meaning:
// IContentService.GetRootContent (once, for the roots' keys), IUmbracoContext
// Factory, IPublishedContentCache.GetById(Guid), the template extensions
// Children() and Ancestors() from Umbraco.Extensions, IPublishedElement
// .Properties, IPublishedProperty.GetValue and IPublishedUrlProvider.GetUrl.
// Compiled against Umbraco 13.13.1 (net8.0), 17.8.2 and 17.10.0--rc.preview
// .205 (net10.0) and 19.0.0-rc3 (net11.0).
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Text;
using Microsoft.AspNetCore.Mvc;
using Umbraco.Cms.Core.Models;
using Umbraco.Cms.Core.Models.PublishedContent;
using Umbraco.Cms.Core.Routing;
using Umbraco.Cms.Core.Services;
using Umbraco.Cms.Core.Web;
using Umbraco.Extensions;

namespace LoadTestDiagnostics;

[ApiController]
[Route("loadtest-heavy")]
public sealed class LoadTestHeavyPageController : ControllerBase
{
    // Menu: every published root, and up to this many children of each.
    private const int MenuChildrenPerRoot = 20;

    // Listing: this many items, depth-first from the first published root.
    private const int ListingItems = 100;

    // The published roots' keys, in sort order. Read from the database once,
    // on the first request after content exists, and kept: the seeded tree's
    // roots do not change during a run, and a database query on every request
    // would add cost that is not page rendering.
    private static Guid[]? s_rootKeys;
    private static readonly object s_rootKeysLock = new();

    private readonly IUmbracoContextFactory _umbracoContextFactory;
    private readonly IPublishedUrlProvider _urlProvider;
    private readonly IContentService _contentService;

    public LoadTestHeavyPageController(
        IUmbracoContextFactory umbracoContextFactory,
        IPublishedUrlProvider urlProvider,
        IContentService contentService)
    {
        _umbracoContextFactory = umbracoContextFactory;
        _urlProvider = urlProvider;
        _contentService = contentService;
    }

    [HttpGet]
    public ContentResult Get()
    {
        using var contextRef = _umbracoContextFactory.EnsureUmbracoContext();
        var cache = contextRef.UmbracoContext.Content;

        List<IPublishedContent> roots = cache is null
            ? new List<IPublishedContent>()
            : RootKeys().Select(key => cache.GetById(key)).OfType<IPublishedContent>().ToList();
        if (roots.Count == 0)
        {
            // Nothing published yet (the seeder has not finished): fail
            // visibly rather than serve an empty page that looks cheap.
            return new ContentResult { StatusCode = 503, Content = "No published content.", ContentType = "text/plain" };
        }

        int nodes = 0, urls = 0, values = 0;
        var html = new StringBuilder(64 * 1024);
        html.Append("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Heavy page</title></head><body><nav><ul>");

        foreach (IPublishedContent root in roots)
        {
            nodes++;
            AppendLink(html, root, ref urls);
            html.Append("<ul>");
            foreach (IPublishedContent child in root.Children().Take(MenuChildrenPerRoot))
            {
                nodes++;
                AppendLink(html, child, ref urls);
                html.Append("</li>");
            }

            html.Append("</ul></li>");
        }

        html.Append("</ul></nav><main>");

        foreach (IPublishedContent item in DescendantsOf(roots[0]).Take(ListingItems))
        {
            nodes++;
            html.Append("<article><ol>");

            // Ancestors() gives the parent first; a breadcrumb starts at the root.
            foreach (IPublishedContent ancestor in item.Ancestors().Reverse())
            {
                AppendLink(html, ancestor, ref urls);
                html.Append("</li>");
            }

            html.Append("</ol><h2>");
            AppendLink(html, item, ref urls);
            html.Append("</li></h2><dl>");

            foreach (IPublishedProperty property in item.Properties)
            {
                object? value = property.GetValue();
                values++;
                html.Append("<dt>").Append(WebUtility.HtmlEncode(property.Alias)).Append("</dt><dd>")
                    .Append(WebUtility.HtmlEncode(Describe(value))).Append("</dd>");
            }

            html.Append("</dl></article>");
        }

        html.Append("</main><footer>nodes=").Append(nodes)
            .Append(" urls=").Append(urls)
            .Append(" values=").Append(values)
            .Append("</footer></body></html>");

        return new ContentResult { StatusCode = 200, Content = html.ToString(), ContentType = "text/html; charset=utf-8" };
    }

    private Guid[] RootKeys()
    {
        Guid[]? keys = s_rootKeys;
        if (keys is not null)
        {
            return keys;
        }

        lock (s_rootKeysLock)
        {
            if (s_rootKeys is null)
            {
                Guid[] found = _contentService.GetRootContent()
                    .Where(c => c.Published)
                    .OrderBy(c => c.SortOrder)
                    .Select(c => c.Key)
                    .ToArray();

                // Keep only a real answer: before the seeder has published
                // anything, ask again on the next request.
                if (found.Length == 0)
                {
                    return found;
                }

                s_rootKeys = found;
            }

            return s_rootKeys;
        }
    }

    private void AppendLink(StringBuilder html, IPublishedContent content, ref int urls)
    {
        string url = _urlProvider.GetUrl(content);
        urls++;
        html.Append("<li><a href=\"").Append(WebUtility.HtmlEncode(url)).Append("\">")
            .Append(WebUtility.HtmlEncode(content.Name)).Append("</a>");
    }

    // Depth-first, children in Umbraco's sort order, the node itself left out:
    // the order Umbraco's own Descendants() gives, built from Children() so it
    // is the same template call on every version. Lazy, so Take() stops the
    // walk early.
    private static IEnumerable<IPublishedContent> DescendantsOf(IPublishedContent content)
    {
        foreach (IPublishedContent child in content.Children())
        {
            yield return child;
            foreach (IPublishedContent descendant in DescendantsOf(child))
            {
                yield return descendant;
            }
        }
    }

    // A short text for any property value, so a converted value (a block list,
    // a media picker, rich text) is touched the way a template touches it.
    private static string Describe(object? value) => value switch
    {
        null => string.Empty,
        string s => s.Length > 200 ? s.Substring(0, 200) : s,
        IPublishedContent c => c.Name ?? string.Empty,
        IEnumerable<IPublishedContent> many => string.Join(", ", many.Select(c => c.Name)),
        System.Collections.IEnumerable e => e.Cast<object?>().Count().ToString(CultureInfo.InvariantCulture) + " item(s)",
        _ => value.ToString() ?? string.Empty,
    };
}
