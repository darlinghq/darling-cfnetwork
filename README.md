# darling-cfnetwork

## Upstream URL

https://github.com/apple-oss-distributions/CFNetwork/tree/CFNetwork-129.20

The Apple sources under `src/` are `CFNetwork-129.20`, which is the newest release
[`apple-oss-distributions/CFNetwork`](https://github.com/apple-oss-distributions/CFNetwork)
publishes — its last tag is dated 2007-03-27 and the repository has not been updated since it
was published in 2021 — so there is no newer Apple release to import.

`src/` is that base plus Darling's own work, which is most of the tree today: the URL loading
subsystem moved in from Foundation (`URL/CFURLConnection.c`, `URL/CFURLRequest.c`,
`URL/CFURLResponse.c`, `URL/CFURLCache.c`, `URL/NSCFURLSession.m`), the cookie store
(`Cookies/`), `CFNetServices.c`, `CFProxySupport.c`, `SharedCode/CFError.c` and `Utils/`.
`darling-framework/`, `include/`, `private_include/`, `tests/` and `src/CMakeLists.txt` are
Darling's own.

## Updating Source

When updating the source code, make sure to refer to the [`Updating Sources`](https://docs.darlinghq.org/contributing/updating-sources/index.html#updating-sources) section from the Darling Docs website. Additional details (if any) can be found in [`darling/notes/UPDATE_SOURCE.md`](darling/notes/UPDATE_SOURCE.md).
