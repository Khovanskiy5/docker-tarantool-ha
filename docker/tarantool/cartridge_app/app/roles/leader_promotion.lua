--[[
  =====================================================================
  Роль для управления выборами лидера в кластере Tarantool 2.11.5
  Картридж 2.16.4 с поддержкой этcd failover и синхронной репликацией
  
  Особенности:
  - Работает в режиме manual election
  - Поддерживает идемпотентные операции повышения лидера
  - Безопасное отключение с ожиданием завершения операций
  - Полная поддержка синхронной репликации
  - Обработка ошибок и retry логика
  - Graceful shutdown при изменении конфигурации
  =====================================================================
]]--

local fiber = require('fiber')
local log = require('log')
local errors = require('errors')


-- =====================================================================
-- КОНСТАНТЫ И ТИПЫ ОШИБОК
-- =====================================================================

--- Ошибка, возникающая при операциях промотирования
local Error = errors.new_class('Error')

--- Максимальное количество попыток повышения лидера
local MAX_PROMOTE_RETRIES = 3

--- Задержка между попытками повышения (в секундах)
local PROMOTE_RETRY_DELAY = 0.5

--- Интервал проверки состояния лидера (в секундах)
local LEADER_CHECK_INTERVAL = 5

--- Таймаут операции повышения лидера (в секундах)
local PROMOTE_TIMEOUT = 10


-- =====================================================================
-- СОСТОЯНИЕ РОЛИ
-- =====================================================================

--- Флаг, указывающий на текущую роль узла в кластере (лидер или реплика)
local is_leader = false

--- Флаг, указывающий, что операция повышения лидера в процессе выполнения
local promote_operation_in_progress = false

--- Fiber объект для фонового монитора статуса лидера
local leader_monitor_fiber = nil

--- Флаг остановки роли для graceful shutdown
local role_stopped = false


-- =====================================================================
-- ВНУТРЕННИЕ ФУНКЦИИ ПОВЫШЕНИЯ ЛИДЕРА
-- =====================================================================

--[[
  Выполняет безопасное повышение текущего узла до лидера.
  
  Функция является идемпотентной и может быть вызвана несколько раз
  без вреда для кластера. Содержит retry логику и обработку ошибок.
  
  Returns:
    - boolean: true если операция успешна
    - table: описание ошибки если операция не удалась
]]--
local function perform_promote_with_retry()
    -- Проверяем, не запущена ли уже операция повышения
    if promote_operation_in_progress then
        log.info('Операция повышения лидера уже в процессе, пропускаем')
        return true
    end

    promote_operation_in_progress = true
    local attempt = 0
    
    while attempt < MAX_PROMOTE_RETRIES do
        attempt = attempt + 1
        
        log.info(
            'Попытка повышения лидера: %d/%d',
            attempt,
            MAX_PROMOTE_RETRIES
        )
        
        -- Выполняем операцию повышения с обработкой ошибок
        local ok, result = Error:pcall(function()
            -- Вызываем встроенную функцию Tarantool для повышения лидера
            -- Эта функция выполняет следующее:
            -- 1. Дожидается синхронизации синхронных пространств
            -- 2. Очищает очередь синхронных операций старого лидера
            -- 3. Назначает текущий узел новым лидером
            box.ctl.promote()
            return true
        end)
        
        if ok then
            log.info('Узел успешно повышен до лидера на попытке %d', attempt)
            promote_operation_in_progress = false
            return true
        end
        
        log.warn('Ошибка при повышении лидера (попытка %d): %s', attempt, tostring(result))
        
        -- Если это не последняя попытка, ждем перед следующей попыткой
        if attempt < MAX_PROMOTE_RETRIES then
            fiber.sleep(PROMOTE_RETRY_DELAY)
        end
    end
    
    -- Если все попытки исчерпаны, логируем ошибку
    local error_msg = string.format(
        'Не удалось повысить лидера после %d попыток',
        MAX_PROMOTE_RETRIES
    )
    log.error(error_msg)
    
    promote_operation_in_progress = false
    return false, Error:new(error_msg)
end


--[[
  Безопасно ждет завершения текущей операции повышения лидера.
  
  Эта функция используется при применении конфигурации для гарантии,
  что предыдущая операция повышения полностью завершена, прежде чем
  начинать новую.
  
  Parameters:
    - timeout: максимальное время ожидания (в секундах)
    
  Returns:
    - boolean: true если операция завершена, false если истек timeout
]]--
local function wait_for_promote_completion(timeout)
    timeout = timeout or PROMOTE_TIMEOUT
    local elapsed = 0
    local wait_step = 0.1
    
    while promote_operation_in_progress and elapsed < timeout do
        fiber.sleep(wait_step)
        elapsed = elapsed + wait_step
    end
    
    if promote_operation_in_progress then
        log.warn(
            'Timeout (%d сек) при ожидании завершения операции повышения',
            timeout
        )
        return false
    end
    
    return true
end


--[[
  Мониторит состояние лидера и при необходимости выполняет повышение.
  
  Эта функция запускается в отдельном fiber и периодически проверяет,
  должен ли текущий узел быть лидером. Если узел должен быть лидером,
  но не является, выполняется операция повышения.
  
  Функция рассчитана на работу в бесконечном цикле и корректно
  обрабатывает ошибки, продолжая работу после них.
]]--
local function leader_monitor_loop()
    log.info('Запущен монитор состояния лидера')
    
    while not role_stopped do
        -- Защищаем цикл от необработанных ошибок
        local ok, err = Error:pcall(function()
            -- Если узел должен быть лидером
            if is_leader then
                -- Выполняем повышение лидера с retry логикой
                local promote_ok, promote_err = perform_promote_with_retry()
                
                if not promote_ok then
                    log.warn('Ошибка повышения лидера: %s', tostring(promote_err))
                end
            end
            
            return true
        end)
        
        if not ok then
            log.error('Критическая ошибка в мониторе лидера: %s', tostring(err))
        end
        
        -- Спим перед следующей проверкой
        fiber.sleep(LEADER_CHECK_INTERVAL)
    end
    
    log.info('Монитор состояния лидера остановлен')
end


-- =====================================================================
-- API ФУНКЦИИ РОЛИ КАРТРИДЖА
-- =====================================================================

--[[
  Инициализирует роль при запуске приложения.
  
  Выполняет следующие операции:
  1. Настраивает режим выборов на manual (внешний failover через etcd)
  2. Отключает fencing для более безопасного поведения
  3. Устанавливает начальное состояние лидера
  4. Выполняет первичное повышение лидера если узел является master
  5. Запускает фоновый монитор для периодической проверки состояния
  
  Parameters:
    - opts: таблица с опциями инициализации
      - opts.is_master: boolean, является ли узел мастером (лидером)
      
  Returns:
    - boolean: true если инициализация успешна
]]--
local function init(opts)
    log.info('Инициализация роли голосования')
    
    -- Проверяем параметры
    if not opts then
        opts = {}
    end
    
    -- Сбрасываем флаг остановки
    role_stopped = false
    promote_operation_in_progress = false
    
    -- Настраиваем Tarantool для работы с внешним failover (etcd)
    -- election_mode = 'manual' означает, что выборы управляются снаружи
    -- election_fencing_enabled = false позволяет избежать ошибок fencing
    local config_ok, config_err = Error:pcall(function()
        box.cfg({
            election_mode = 'manual',
            election_fencing_enabled = false,
        })
        return true
    end)
    
    if not config_ok then
        log.error('Ошибка конфигурации box.cfg: %s', tostring(config_err))
        return false
    end
    
    -- Устанавливаем начальное состояние
    is_leader = opts.is_master or false
    
    -- Если узел является master, выполняем первичное повышение
    if is_leader then
        log.info('Узел инициирован как мастер (лидер)')
        
        -- Выполняем первичное повышение с retry логикой
        local promote_ok, promote_err = perform_promote_with_retry()
        
        if not promote_ok then
            log.warn('Ошибка первичного повышения лидера: %s', tostring(promote_err))
            -- Не прерываем инициализацию, т.к. это может быть временная проблема
        end
    else
        log.info('Узел инициирован как реплика')
    end
    
    -- Запускаем фоновый монитор состояния лидера
    if leader_monitor_fiber == nil or not leader_monitor_fiber:status() then
        leader_monitor_fiber = fiber.new(leader_monitor_loop)
        leader_monitor_fiber:name('cartridge_app-leader-monitor')
        log.info('Запущен фоновый монитор лидера')
    end
    
    log.info('Роль голосования инициализирована успешно')
    return true
end


--[[
  Функция валидации конфигурации.
  
  Вызывается Картриджем перед применением новой конфигурации.
  В данном случае мы не выполняем специальную валидацию конфигурации,
  поэтому просто разрешаем применение.
  
  Parameters:
    - conf_new: новая конфигурация
    - conf_old: старая конфигурация
    
  Returns:
    - boolean: true если конфигурация валидна
]]--
local function validate_config(conf_new, conf_old)
    log.debug('Валидация конфигурации роли голосования')
    return true
end


--[[
  Применяет изменения конфигурации к роли.
  
  Вызывается Картриджем когда конфигурация изменилась. Функция:
  1. Ждет завершения текущей операции повышения лидера
  2. Обновляет состояние лидера в соответствии с новой конфигурацией
  3. Выполняет повышение лидера если узел стал мастером
  
  Выполняется автоматически для обеспечения консистентности состояния.
  
  Parameters:
    - conf: новая конфигурация (не используется в данной роли)
    - opts: таблица с опциями применения
      - opts.is_master: boolean, является ли узел мастером в новой конфигурации
      
  Returns:
    - boolean: true если применение успешно
]]--
local function apply_config(conf, opts)
    log.info('Применение новой конфигурации')
    
    -- Проверяем параметры
    if not opts then
        opts = {}
    end
    
    -- Ждем завершения предыдущей операции повышения с таймаутом
    local wait_ok = wait_for_promote_completion(PROMOTE_TIMEOUT)
    
    if not wait_ok then
        log.warn('Timeout при ожидании завершения операции повышения')
        -- Продолжаем, несмотря на timeout
    end
    
    -- Сохраняем старое состояние для логирования
    local was_leader = is_leader
    local new_is_leader = opts.is_master or false
    
    -- Обновляем состояние лидера
    is_leader = new_is_leader
    
    -- Логируем изменение статуса
    if was_leader and not new_is_leader then
        log.info('Узел понижен со статуса лидера до реплики')
    elseif not was_leader and new_is_leader then
        log.info('Узел повышен со статуса реплики до лидера')
    end
    
    -- Если узел стал лидером, выполняем повышение
    if is_leader and not was_leader then
        log.info('Применение конфигурации: повышение узла до лидера')
        
        local promote_ok, promote_err = perform_promote_with_retry()
        
        if not promote_ok then
            log.error('Ошибка повышения при применении конфигурации: %s', tostring(promote_err))
        end
    end
    
    log.info('Конфигурация применена успешно')
    return true
end


--[[
  Остановка роли при завершении приложения.
  
  Функция выполняет graceful shutdown:
  1. Устанавливает флаг остановки для монитора лидера
  2. Ждет завершения фонового монитора
  3. Ждет завершения текущей операции повышения лидера
  
  Returns:
    - boolean: true если остановка успешна
]]--
local function stop()
    log.info('Остановка роли голосования')
    
    -- Устанавливаем флаг остановки для монитора
    role_stopped = true
    
    -- Даем время на завершение монитора
    if leader_monitor_fiber and leader_monitor_fiber:status() then
        -- Ждем максимум 5 секунд на завершение монитора
        local start_time = fiber.time()
        while leader_monitor_fiber:status() and fiber.time() - start_time < 5 do
            fiber.sleep(0.1)
        end
        
        if leader_monitor_fiber:status() == 'dead' then
            log.info('Фоновый монитор лидера остановлен')
        else
            log.warn('Фоновый монитор лидера не остановился за отведенное время')
        end
    end
    
    -- Ждем завершения текущей операции повышения
    wait_for_promote_completion(5)
    
    log.info('Роль голосования остановлена')
    return true
end


-- =====================================================================
-- ПУБЛИЧНЫЙ API И ЭКСПОРТ
-- =====================================================================

return {
    -- Обязательные поля Картриджа
    role_name = 'app.roles.leader_promotion',
    
    -- Callback функции жизненного цикла роли
    init = init,
    stop = stop,
    validate_config = validate_config,
    apply_config = apply_config,
}
