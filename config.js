// Вставьте сюда данные проекта Supabase.
// Supabase Dashboard -> Project Settings -> API
const SUPABASE_URL = 'https://foto-26.ru/api/cloudshop';
const SUPABASE_ANON_KEY = 'sb_publishable_seHlOPu_cbFZOCmqG9UCzQ_9411endl';

// Вход сотрудников по логину и паролю.
// Логин сотрудника превращается во внутренний адрес вида login@STAFF_EMAIL_DOMAIN (писем туда не отправляем).
const STAFF_EMAIL_DOMAIN = 'staff.polaroid.local';
// true — без входа сайт не открывается. Включаем после того, как у всех сотрудников появятся логины.
const STAFF_LOGIN_REQUIRED = true;

// Preserve existing staff sessions after changing the network route.
const SUPABASE_AUTH_STORAGE_KEY = 'sb-tmxluzvymwldtxbaiekn-auth-token';
