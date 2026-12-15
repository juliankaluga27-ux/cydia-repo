<?php
// Skopiuj ten plik jako config.php i wpisz dane bazy MySQL z panelu hostingu.
return [
    'db_host' => 'localhost',
    'db_name' => 'nazwa_bazy',
    'db_user' => 'uzytkownik_bazy',
    'db_pass' => 'haslo_bazy',

    // Po założeniu swojego konta zmień na false, żeby nikt obcy nie mógł się zarejestrować.
    'allow_registration' => true,
];
