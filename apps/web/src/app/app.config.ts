import {
  ApplicationConfig,
  provideBrowserGlobalErrorListeners,
  provideZonelessChangeDetection,
} from '@angular/core';
import {
  provideRouter,
  RouteReuseStrategy,
  withPreloading,
} from '@angular/router';
import { routes } from './app.routes';
import { MatteryaPreloadStrategy } from './core/routing/matterya-preload.strategy';
import { TabReuseStrategy } from './core/routing/tab-reuse.strategy';

export const appConfig: ApplicationConfig = {
  providers: [
    provideZonelessChangeDetection(),
    provideBrowserGlobalErrorListeners(),
    // Instagram/iOS tab feel: reuse Feed/Hubs/Masquerade/Messages/Me + idle preload.
    provideRouter(routes, withPreloading(MatteryaPreloadStrategy)),
    { provide: RouteReuseStrategy, useClass: TabReuseStrategy },
  ],
};
