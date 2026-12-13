export const environment = {
  production: true,
  /** Bump to force hashed main/runtime + CDN index refresh. */
  buildId: '20261213-feed-video-mount',
  supabaseUrl: 'https://bpdkltgikgbnfjswdbaj.supabase.co',
  supabaseAnonKey: 'sb_publishable_17VL78hCv9BVez2c4lIqFQ_MUv1iOHb',
  graphqlEndpoint: 'https://api.matterya.com/graphql',
  apiBaseUrl: 'https://api.matterya.com',
  livekitUrl: 'wss://world-app-9jjcc056.livekit.cloud',
  pushPublicKey:
    'BJBK13EqL_dxU_VIiuUOJam93OTxcdqOBE1UDRraZ85g864U-gmlFSu8lt5V8FGdv5_tM_hftrH2cAEI--4oIZ0',
  // Google Maps JS API key — required for hybrid globe (iOS MapKit equivalent).
  // Enable Maps JavaScript API; HTTP referrer restrictions for matterya.com / localhost.
  googleMapsApiKey: 'AIzaSyAiQNsi2rY7EjGMrWQm6IW7_-DqOyR75cs',
  // Optional Cloud Map ID for vector/3D globe styling
  googleMapsMapId: '',
  useDemoDataset: false,
  pexelsApiKey: 'gN9dMuDmlYiMu1AjIEHZcpoemMfHhfWhAmi71jrRssq5I5AIVIl6D3Ll',
};
