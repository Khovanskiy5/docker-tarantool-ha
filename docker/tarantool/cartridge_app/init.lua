#!/usr/bin/env tarantool

require('strict').on()

-- Настройка путей для загрузки модулей приложения
-- из корневой директории приложения
if package.setsearchroot ~= nil then
    package.setsearchroot()
else
    -- Workaround для rocks loading в tarantool 1.10
    -- Может быть удалён в tarantool > 2.2
    -- По умолчанию tarantool ищет require('mymodule') в текущей директории
    -- и в путях package.path и package.cpath.
    -- Если запустить приложение из корневой директории - всё работает,
    -- но если запустить "tarantool myapp/init.lua" из других мест,
    -- то модули не загружаются правильно из myapp/.rocks.
    local fio = require('fio')
    local app_dir = fio.abspath(fio.dirname(arg[0]))
    package.path = app_dir .. '/?.lua;' .. package.path
    package.path = app_dir .. '/?/init.lua;' .. package.path
    package.path = app_dir .. '/.rocks/share/tarantool/?.lua;' .. package.path
    package.path = app_dir .. '/.rocks/share/tarantool/?/init.lua;' .. package.path
    package.cpath = app_dir .. '/?.so;' .. package.cpath
    package.cpath = app_dir .. '/?.dylib;' .. package.cpath
    package.cpath = app_dir .. '/.rocks/lib/tarantool/?.so;' .. package.cpath
    package.cpath = app_dir .. '/.rocks/lib/tarantool/?.dylib;' .. package.cpath
end

local has_module, compat = pcall(require, 'compat')
if has_module then
    compat.fiber_slice_default = 'new'
end

-- Настройка Cartridge с отключением control sockets через пустую строку
-- (console_sock ожидает строку, пустая строка отключает Unix-сокеты)
local cartridge = require('cartridge')

local ok, err = cartridge.cfg({
    roles = {
        'cartridge.roles.vshard-storage',
        'cartridge.roles.vshard-router',
        'cartridge.roles.metrics',
        'app.roles.leader_promotion',
    },
})

assert(ok, tostring(err))

-- Регистрация админ-функции для использования с командой 'cartridge admin'
local admin = require('app.admin')
admin.init()

-- Настройка экспорта метрик
local metrics = require('cartridge.roles.metrics')
metrics.set_export({
    {
        path = '/metrics',
        format = 'prometheus'
    },
    {
        path = '/health',
        format = 'health'
    }
})
