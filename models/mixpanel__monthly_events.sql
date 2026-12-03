{{
    config(
        materialized='incremental' if mixpanel.is_incremental_compatible() else 'table',
        unique_key='unique_key',
        incremental_strategy='insert_overwrite' if target.type in ('bigquery', 'spark', 'databricks') else 'delete+insert',
        partition_by={
            "field": "date_month", 
            "data_type": "date"
            } if target.type not in ('spark', 'databricks', 'duckdb') 
            else ['date_month'],
        cluster_by=['date_month', 'event_type', 'source_relation'],
        file_format='delta'
    )
}}

with events as (

    select 
        source_relation,
        event_type,
        occurred_at,
        unique_event_id,
        people_id,
        cast( {{ dbt.date_trunc('month', 'occurred_at') }} as date) as date_month

    from {{ ref('mixpanel__event') }}

    {% if is_incremental() %}
    where date_day >= {{ mixpanel.mixpanel_lookback(from_date="max(date_month)", datepart='month', interval=2) }}
    {% endif %}
),

user_first_events as (

    select
        source_relation,
        people_id,
        event_type,
        cast( {{ dbt.date_trunc('month', 'first_event_day') }} as date) as first_month
    from {{ ref('int_mixpanel__user_first_event') }}
),

month_totals as (
    
    select 
        source_relation,
        date_month,
        count(distinct people_id) as total_monthly_active_users
    from events
    group by 1,2
),

sub as (
-- aggregate number of events to the month
        select
            source_relation,
            people_id,
            event_type,
            date_month,
            count(unique_event_id) as number_of_events

        from events
        {{ dbt_utils.group_by(n=4) }}
), 

user_monthly_events as (

    select 
        sub.*, 
        -- first time a user did this kind of event (all time)
        user_first_events.first_month,

        -- last month that the user performed this kind of event during
        lag(sub.date_month, 1) over(partition by sub.people_id, sub.event_type {{ fivetran_utils.partition_by_source_relation(package_name='mixpanel', alias='sub') }} order by sub.date_month asc) previous_month_with_event

    from sub
    left join user_first_events
        on sub.people_id = user_first_events.people_id
        and sub.event_type = user_first_events.event_type
        and sub.source_relation = user_first_events.source_relation
),

event_months as (

    select distinct
        source_relation,
        event_type,
        date_month
    from sub
),

-- users churn during the calendar month they stop performing an event, which may be a month with no
-- activity at all for that event type. the month after each active month is therefore included below
-- so churn is counted in the month it happened rather than the next month with activity.
following_months as (

    select
        source_relation,
        event_type,
        cast( {{ dbt.dateadd('month', 1, 'date_month') }} as date) as date_month
    from event_months
),

month_spine_union as (

    select
        source_relation,
        event_type,
        date_month
    from event_months

    union all

    select
        source_relation,
        event_type,
        date_month
    from following_months
),

source_relation_months as (

    select
        source_relation,
        max(date_month) as last_date_month
    from month_totals
    group by 1
),

month_spine as (
-- cap the spine at the last month of activity so no month is added beyond the range of the data
    select distinct
        month_spine_union.source_relation,
        month_spine_union.event_type,
        month_spine_union.date_month

    from month_spine_union
    inner join source_relation_months
        on month_spine_union.source_relation = source_relation_months.source_relation
    where month_spine_union.date_month <= source_relation_months.last_date_month
),

monthly_metrics as (

    select 
        month_spine.source_relation,
        month_spine.date_month,
        month_spine.event_type,
        coalesce(month_totals.total_monthly_active_users, 0) as total_monthly_active_users,

        count(distinct user_monthly_events.people_id) as number_of_users,
        count( distinct case when user_monthly_events.first_month = user_monthly_events.date_month then user_monthly_events.people_id end) as number_of_new_users,

        -- defining repeat user as someone who also performed this action the previous month
        count(distinct case when user_monthly_events.previous_month_with_event is not null and 
            {{ dbt.datediff('user_monthly_events.previous_month_with_event', 'user_monthly_events.date_month', 'month') }} = 1
            then user_monthly_events.people_id end) as number_of_repeat_users,

        -- defining return user as someone who has performed this action farther in the past
        count(distinct case when user_monthly_events.first_month < user_monthly_events.date_month
            and not coalesce({{ dbt.datediff('user_monthly_events.previous_month_with_event', 'user_monthly_events.date_month', 'month') }} = 1, false)
            then user_monthly_events.people_id end) as number_of_return_users,

        coalesce(sum(user_monthly_events.number_of_events), 0) as number_of_events

    from month_spine

    left join user_monthly_events
        on month_spine.source_relation = user_monthly_events.source_relation
        and month_spine.event_type = user_monthly_events.event_type
        and month_spine.date_month = user_monthly_events.date_month

    left join month_totals 
        on month_spine.source_relation = month_totals.source_relation
        and month_spine.date_month = month_totals.date_month
    {{ dbt_utils.group_by(n=4) }}
),

monthly_metrics_lagged as (

    select
        monthly_metrics.*,

        lag(date_month, 1) over(partition by event_type {{ fivetran_utils.partition_by_source_relation(package_name='mixpanel') }} order by date_month asc) as previous_date_month,
        lag(number_of_users, 1) over(partition by event_type {{ fivetran_utils.partition_by_source_relation(package_name='mixpanel') }} order by date_month asc) as previous_month_users

    from monthly_metrics
),

-- add churn!
final as (

    select
        source_relation,
        date_month,
        event_type,
        total_monthly_active_users,
        number_of_users,
        number_of_new_users,
        number_of_repeat_users,
        number_of_return_users,
        number_of_events,

        -- subtract the repeat users from the previous calendar month's total users to get the # churned
        -- note: churned users refer to users who did something last calendar month and not this month, so
        -- the previous row only counts when it is the month directly before this one
        case
            when {{ dbt.datediff('previous_date_month', 'date_month', 'month') }} = 1
                then coalesce(previous_month_users - number_of_repeat_users, 0)
            else 0
        end as number_of_churn_users,

        date_month || '-' || event_type || '-' || source_relation as unique_key, -- for incremental model :)
        current_date as dbt_run_date

    from monthly_metrics_lagged
)

select * from final
{% if is_incremental() %}
where date_month >= {{ mixpanel.mixpanel_lookback(from_date="max(date_month)", datepart='month', interval=1) }}
{% endif %}
