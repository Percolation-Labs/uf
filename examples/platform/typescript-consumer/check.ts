
import {createClient} from './.uf/client';
const client = createClient({baseUrl:'http://localhost:8787',token:'test'});
client.estimate({submit:{units:3,price:4},key:'one'});
client.estimate({resume:'one'});
client.later({submit:{units:3,price:4},key:'one',at:1});
// @ts-expect-error scheduled submission requires at
client.later({submit:{units:3,price:4},key:'one'});
// @ts-expect-error input has an incorrect field type
client.estimate({submit:{units:'three',price:4},key:'one'});
// @ts-expect-error idempotency key required
client.estimate({submit:{units:3,price:4}});
