import { bootstrapApplication } from '@angular/platform-browser';
import { appConfig } from './app/app.config';
import { AppComponent } from './app/app';

// Zoneless + TabReuseStrategy + MatteryaPreloadStrategy all come from appConfig.
// (main previously bootstrapped a bare provideRouter and dropped tab reuse —
// every Feed↔Hubs tap remounted the page.)
bootstrapApplication(AppComponent, appConfig).catch((err) =>
  console.error(err)
);
