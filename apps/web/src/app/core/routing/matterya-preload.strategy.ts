import { Injectable } from '@angular/core';
import { PreloadingStrategy, Route } from '@angular/router';
import { Observable, of, timer } from 'rxjs';
import { mergeMap } from 'rxjs/operators';

/**
 * Preload primary Matterya tabs + Sparks/watch only, after a short idle delay
 * so first Feed paint is not racing Messages/Studio chunks.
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
    if (!MatteryaPreloadStrategy.ALLOW.has(path)) {
      return of(null);
    }
    // Feed itself is already loading — delay the rest so AV wins the network.
    const delayMs = path === '' || path === 'feed' ? 0 : 900;
    return timer(delayMs).pipe(mergeMap(() => load()));
  }
}
