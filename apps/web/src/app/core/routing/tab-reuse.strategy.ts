import { ActivatedRouteSnapshot, DetachedRouteHandle, RouteReuseStrategy } from '@angular/router';

/**
 * Keep primary tab pages alive across taps (Feed / Masquerade / Hubs / Messages / Me)
 * so scroll, media focus, and ContentCache paint survive navigation — iOS tab restore.
 */
const CACHED_TAB_PATHS = new Set([
  '',
  'feed',
  'hubs',
  'anonymous',
  'messages',
  'me',
]);

function tabPath(route: ActivatedRouteSnapshot): string | null {
  const path = route.routeConfig?.path;
  if (path == null) return null;
  if (!CACHED_TAB_PATHS.has(path)) return null;
  // Never cache parameterized / nested watch routes.
  if (route.firstChild) return null;
  return path === '' ? 'feed' : path;
}

export class TabReuseStrategy implements RouteReuseStrategy {
  private readonly handlers = new Map<string, DetachedRouteHandle>();

  shouldDetach(route: ActivatedRouteSnapshot): boolean {
    return tabPath(route) != null;
  }

  store(route: ActivatedRouteSnapshot, handle: DetachedRouteHandle | null): void {
    const key = tabPath(route);
    if (!key) return;
    if (handle) this.handlers.set(key, handle);
    else this.handlers.delete(key);
  }

  shouldAttach(route: ActivatedRouteSnapshot): boolean {
    const key = tabPath(route);
    return !!key && this.handlers.has(key);
  }

  retrieve(route: ActivatedRouteSnapshot): DetachedRouteHandle | null {
    const key = tabPath(route);
    if (!key) return null;
    return this.handlers.get(key) ?? null;
  }

  shouldReuseRoute(future: ActivatedRouteSnapshot, curr: ActivatedRouteSnapshot): boolean {
    return future.routeConfig === curr.routeConfig;
  }
}
