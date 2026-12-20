import { Injectable } from '@angular/core';
import { PreloadingStrategy, Route } from '@angular/router';
import { Observable, of } from 'rxjs';

/**
 * Preload primary Matterya tabs + Sparks/watch only.
 * PreloadAllModules raced Messages/Studio/admin against first Feed AV.
 */
@Injectable({ providedIn: 'root' })
export class MatteryaPreloadStrategy implements PreloadingStrategy {
  private static readonly ALLOW = new Set([
    '',
    'feed',
    'hubs',
    'hubs/watch/:id',
    'play/watch/:id',
    'sparks/:country',
    'reels/:country',
    'anonymous',
    'messages',
    'me',
    'post/:id',
  ]);

  preload(route: Route, load: () => Observable<unknown>): Observable<unknown> {
    const path = String(route.path ?? '');
    if (MatteryaPreloadStrategy.ALLOW.has(path)) {
      return load();
    }
    return of(null);
  }
}
