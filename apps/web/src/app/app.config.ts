import { ApplicationConfig, provideBrowserGlobalErrorListeners } from '@angular/core';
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
    provideBrowserGlobalErrorListeners(),
    provideRouter(routes, withPreloading(MatteryaPreloadStrategy)),
    { provide: RouteReuseStrategy, useClass: TabReuseStrategy },
  ],
};
